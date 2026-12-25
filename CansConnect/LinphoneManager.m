//
//  LinphoneManager.m
//  CansConnect
//

#import "LinphoneManager.h"
#import "CANSSignInUserStore.h"
#import <CommonCrypto/CommonDigest.h>
#import <CansConnect/CansConnect-Swift.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static LinphoneCore *theLinphoneCore = nil;
static NSString *const kCANSApiLoginURL = @"com.canscloud.apiLoginURL";
// Per sign-in address (`<extension>@<sign-in domain>`, the same key as the access token), so a
// session check always calls the server that account signed in to. The trailing "." keeps the
// global key above out of a prefix match.
static NSString *const kCANSApiLoginURLKeyPrefix = @"com.canscloud.apiLoginURL.";
NSString *const kLinphoneRegistrationUpdate = @"LinphoneRegistrationUpdate";
NSString *const kLinphoneCallStateUpdate = @"LinphoneCallStateUpdate";
NSString *const kLinphoneAudioDeviceUpdate = @"LinphoneAudioDeviceUpdate";
NSString *const kLinphoneRemoteVideoStateUpdate = @"LinphoneRemoteVideoStateUpdate";
NSString *const kCansCustomRegistrationEvent = @"CansCustomRegistrationEvent";
NSString *const kLinphoneAccountRemovalSettled = @"LinphoneAccountRemovalSettled";
static const double kAccountRemovalRegisteringTimeoutSec = 8.0;
static const double kAccountRemovalAuthGraceSec = 3.0;

// Prototypes for C callbacks
static void linphone_iphone_registration_state(LinphoneCore *lc,
                                               LinphoneProxyConfig *cfg,
                                               LinphoneRegistrationState state,
                                               const char *message);

static void linphone_iphone_global_state_changed(LinphoneCore *lc,
                                                 LinphoneGlobalState state,
                                                 const char *message);

static void linphone_iphone_popup_password_request(LinphoneCore *lc,
                                                   LinphoneAuthInfo *auth_info,
                                                   LinphoneAuthMethod method);

static void linphone_iphone_call_state(LinphoneCore *lc, LinphoneCall *call,
                                        LinphoneCallState state,
                                        const char *message);

static void linphone_iphone_audio_device_changed(LinphoneCore *lc,
                                                 LinphoneAudioDevice *device);

static void linphone_iphone_audio_devices_list_updated(LinphoneCore *lc);

static void linphone_iphone_message_received(LinphoneCore *lc, LinphoneChatRoom *room, LinphoneChatMessage *message);

// Per-message callbacks (Linphone 5.x — set on each outgoing LinphoneChatMessage object)
static void lm_chat_msg_state_changed(LinphoneChatMessage *msg, LinphoneChatMessageState state);
static void lm_img_msg_state_changed(LinphoneChatMessage *msg, LinphoneChatMessageState state);
static void lm_incoming_img_state_changed(LinphoneChatMessage *msg, LinphoneChatMessageState state);
static void lm_incoming_msg_state_changed(LinphoneChatMessage *msg, LinphoneChatMessageState state);
static void lm_img_progress(LinphoneChatMessage *msg, LinphoneContent *content, size_t offset, size_t total);

static void linphone_iphone_info_received(LinphoneCore *lc, LinphoneCall *call, const LinphoneInfoMessage *msg);
static void linphone_iphone_chat_room_state_changed(LinphoneCore *lc, LinphoneChatRoom *room, LinphoneChatRoomState state);

// [SPLIT] TEMP BEGIN - remove before commit (docs/plan-split-call-hang-up.md, step 0)
static void SplitProbeWrite(NSString *line) {
  static NSDateFormatter *fmt;
  static dispatch_queue_t queue;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    fmt = [NSDateFormatter new];
    fmt.dateFormat = @"HH:mm:ss.SSS";
    queue = dispatch_queue_create("split.probe", DISPATCH_QUEUE_SERIAL);
  });
  NSDate *now = [NSDate date];
  NSLog(@"[SPLIT] %@", line);
  dispatch_block_t write = ^{
    NSString *text = [NSString stringWithFormat:@"%@ pid=%d %@\n", [fmt stringFromDate:now], getpid(), line];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/split-probe.log"];
    FILE *f = fopen(path.UTF8String, "a");
    if (f) { fputs(text.UTF8String, f); fclose(f); }
  };
  // Synchronous: the abort under test would lose a queued line.
  dispatch_sync(queue, write);
}

static NSString *SplitProbeAutoMode(void) {
  NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/split-auto"];
  NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
  return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// devicectl can't delete a file: at launch, "off" in split-auto removes split-auto itself.
__attribute__((constructor)) static void SplitProbeCleanUp(void) {
  if (![SplitProbeAutoMode() isEqualToString:@"off"]) return;
  [[NSFileManager defaultManager] removeItemAtPath:
      [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/split-auto"] error:nil];
}

// Main thread only. "BAD" marks a broken step 0 check.
static void SplitProbeDump(NSString *tag) {
  if (!theLinphoneCore) return;
  LinphoneCall *current = linphone_core_get_current_call(theLinphoneCore);
  LinphoneConference *conf = linphone_core_get_conference(theLinphoneCore);
  NSString *confText = @"none";
  if (conf) {
    char *cs = linphone_conference_state_to_string(linphone_conference_get_state(conf));
    confText = [NSString stringWithFormat:@"%s/%d", cs ?: "?", linphone_conference_get_participant_count(conf)];
    if (cs) bctbx_free(cs);
  }
  NSMutableString *out = [NSMutableString stringWithFormat:@"%@ n=%d conf=%@ current=%@", tag,
                          linphone_core_get_calls_nb(theLinphoneCore), confText, current ? @"yes" : @"NONE"];
  int running = 0, stale = 0;
  int i = 0;
  for (const bctbx_list_t *it = linphone_core_get_calls(theLinphoneCore); it != NULL; it = it->next, i++) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    const LinphoneAddress *addr = linphone_call_get_remote_address(call);
    LinphoneCallState state = linphone_call_get_state(call);
    BOOL attached = linphone_call_get_conference(call) != NULL;
    BOOL param = linphone_call_params_get_local_conference_mode(linphone_call_get_params(call));
    LinphoneCallStats *stats = linphone_call_get_audio_stats(call);
    float up = stats ? linphone_call_stats_get_upload_bandwidth(stats) : -1;
    float down = stats ? linphone_call_stats_get_download_bandwidth(stats) : -1;
    if (stats) linphone_call_stats_unref(stats);
    if (state == LinphoneCallStateStreamsRunning && !attached) running++;
    if (param && !attached) stale++;
    [out appendFormat:@" | #%d %s %s%s attached=%d param=%d up=%.0f down=%.0f mic=%.0f spk=%.0f", i,
     addr ? (linphone_address_get_username(addr) ?: "?") : "?", linphone_call_state_to_string(state),
     call == current ? "*" : "", attached, param, up, down,
     linphone_call_get_record_volume(call), linphone_call_get_play_volume(call)];
  }
  if (running > 1) [out appendFormat:@" || BAD running=%d", running];
  if (stale > 0) [out appendFormat:@" || BAD staleConfParam=%d", stale];
  SplitProbeWrite(out);
}

static void SplitProbeFollow(NSString *tag) {
  SplitProbeDump(tag);
  for (NSNumber *delay in @[@0.2, @0.5, @1.0, @1.5, @3.0, @5.0, @8.0]) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      SplitProbeDump([NSString stringWithFormat:@"%@+%.1fs", tag, delay.doubleValue]);
    });
  }
}

// Reports a blocked main thread (a dead button that never reaches native) for 60 s after a split.
static void SplitProbeWatchMain(void) {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    for (int i = 0; i < 120; i++) {
      dispatch_semaphore_t sem = dispatch_semaphore_create(0);
      dispatch_async(dispatch_get_main_queue(), ^{ dispatch_semaphore_signal(sem); });
      if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC))) != 0) {
        SplitProbeWrite(@"MAIN BLOCKED > 0.5s");
      }
      usleep(500000);
    }
  });
}
// [SPLIT] TEMP END

@interface LinphoneManager () {
  BOOL _echoTesterRunning;
  // Tracks last-known remote camera state to suppress duplicate/spurious events
  // (mirrors Android's lastRemoteCameraOnState). Reset to -1 (unknown) on End/Error/Released.
  int _lastRemoteCameraOnState; // -1=unknown, 0=off, 1=on
  // callId from a VoIP push that arrived before the core finished initializing.
  // Consumed and cleared inside createLinphoneCore after linphone_core_start.
  NSString *_pendingVoIPCallId;
  // PausedByRemote watchdog: auto-terminates a call that stays in PausedByRemote
  // longer than 45s (remote lost internet after sending a hold re-INVITE).
  dispatch_block_t _pausedByRemoteWatchdog;
  LinphoneCall *_pausedByRemoteCall;
  // Video-dead ghost watchdog: 5s polling timer that terminates a video call when
  // remote video RTP stays below the floor for kVideoDeadThresholdSec seconds.
  // Complements nortp_timeout, which the SIP proxy (Flexisip) defeats by forwarding
  // RTCP RRs even after RTP dies from the peer's dropped internet.
  dispatch_source_t _videoDeadTimer;
  LinphoneCall *_videoDeadCall;
  int _videoDeadTicks;
  // ROLLED BACK : Dual APNs push (VoIP + remote token combined) reverted to VoIP-only due to
  // killed-app CallKit regression. _lastRemoteAPNsToken is retained by injectRemoteAPNsToken:
  // below (stored but not applied) for potential future rework.
  NSString *_lastRemoteAPNsToken;
  // `username@domain` → ref'd LinphoneAccount (NSValue) that removeAccountAtIndex: is holding back
  // until its REGISTER in flight ends. Main thread only.
  NSMutableDictionary<NSString *, NSValue *> *_accountsPendingRemoval;
  // `username@domain` of removed accounts whose unregister ended Cleared, for the settled state.
  // Only identities in _accountsPendingRemoval or _accountsUnregistering are recorded. Main thread only.
  NSMutableSet<NSString *> *_accountsClearedAfterRemoval;
  // `username@domain` of accounts removeAccountNow: removed and is waiting on for an unregister
  // result (the auth grace). Main thread only.
  NSMutableSet<NSString *> *_accountsUnregistering;
  void (^_pendingSplit)(BOOL split);
  NSUInteger _splitToken;
  NSUInteger _resumeToken;
}
@end

static const NSTimeInterval kCallPollIntervalSec = 0.1;
static const int kSplitWaitPolls = 50;   // 5 s
static const int kResumeWaitPolls = 50;  // 5 s

// Runs `check` on the main queue, now and then every 100 ms, until it returns YES or `pollsLeft`
// runs out; the last run gets timedOut = YES. Never blocks the main thread.
static void PollOnMain(int pollsLeft, BOOL (^check)(BOOL timedOut)) {
  BOOL timedOut = pollsLeft <= 0;
  if (check(timedOut) || timedOut) return;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCallPollIntervalSec * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
    PollOnMain(pollsLeft - 1, check);
  });
}

// Video-dead watchdog constants — mirrors Android L3 (video dead detector) but proactive.
// Poll every 5s, terminate after 4 consecutive dead ticks = 20s.
static const NSTimeInterval kVideoDeadCheckIntervalSec = 5.0;
static const int kVideoDeadThresholdTicks = 4;   // 4 × 5s = 20s
static const float kVideoDeadBandwidthKbps = 1.0f;

@implementation LinphoneManager

// +load runs at binary-image load time, before main() and before any app code.
// Registering here guarantees the observer exists when AppDelegate first runs.
+ (void)load {
  [[NSNotificationCenter defaultCenter]
      addObserver:self
         selector:@selector(handleEarlyVoIPPushWakeup:)
             name:@"CansEarlyVoIPPushWakeup"
           object:nil];
}

// Handles CansEarlyVoIPPushWakeup posted by CansBase.initializeCoreForPushWakeup.
// NotificationCenter delivers on the posting thread; createLinphoneCore always dispatches to main.
// Safe to call multiple times — createLinphoneCore and setPendingVoIPCallId are both idempotent.
+ (void)handleEarlyVoIPPushWakeup:(NSNotification *)notif {
  NSString *callId = notif.userInfo[@"callId"] ?: @"";
  NSLog(@"[LinphoneManager] handleEarlyVoIPPushWakeup: callId=%@",
        callId.length ? callId : @"(early-init, no callId)");
  [[self sharedInstance] setPendingVoIPCallId:callId];
  [[self sharedInstance] createLinphoneCore];
}

// Stores callId for processing after the core finishes starting.
// If the core is already running, processes the push immediately.
- (void)setPendingVoIPCallId:(NSString *)callId {
  if (!callId.length) return;
  if (theLinphoneCore) {
    NSLog(@"[LinphoneManager] setPendingVoIPCallId: core ready — processing immediately: %@", callId);
    [self processPushNotification:callId];
  } else {
    NSLog(@"[LinphoneManager] setPendingVoIPCallId: core not ready — deferring: %@", callId);
    _pendingVoIPCallId = callId;
  }
}

+ (instancetype)sharedInstance {
  static LinphoneManager *sharedInstance = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    sharedInstance = [[self alloc] init];
  });
  return sharedInstance;
}

- (void)lpConfigSetString:(LinphoneConfig *)config
                    value:(NSString *)value
                   forKey:(NSString *)key
                inSection:(NSString *)section {
  if (!key || !config)
    return;
  linphone_config_set_string(config, [section UTF8String], [key UTF8String],
                             value ? [value UTF8String] : NULL);
}

+ (NSString *)documentFile:(NSString *)file {
  NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                       NSUserDomainMask, YES);
  NSString *documentsPath = [paths objectAtIndex:0];
  return [documentsPath stringByAppendingPathComponent:file];
}

+ (NSString *)dataFile:(NSString *)file {
  // For non-shared core, we use the standard data directory
  LinphoneFactory *factory = linphone_factory_get();
  const char *dataDir = linphone_factory_get_data_dir(factory, NULL);
  NSString *fullPath = [NSString stringWithUTF8String:dataDir];

  // Ensure directory exists
  [[NSFileManager defaultManager] createDirectoryAtPath:fullPath
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];

  return [fullPath stringByAppendingPathComponent:file];
}

- (void)createLinphoneCore {
  __weak typeof(self) weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (theLinphoneCore) {
      NSLog(@"[LinphoneManager] createLinphoneCore: Core already exists, skipping.");
      return;
    }
    NSLog(@"[LinphoneManager] createLinphoneCore: Started on Main Thread");

    [[[CANSSignInUserStore alloc] initWithDefaults:[NSUserDefaults standardUserDefaults]]
        removeLegacyAccountPermissions];

    LinphoneFactory *factory = linphone_factory_get();
    if (!factory) {
      NSLog(@"[LinphoneManager] FATAL ERROR: linphone_factory_get() returned "
            @"NULL!");
      return;
    }
    NSLog(@"[LinphoneManager] Factory initialized at: %p", factory);

    // Initialize logging service early to set up global SDK state
    LinphoneLoggingService *logService = linphone_logging_service_get();
    if (logService) {
      linphone_logging_service_set_log_level(logService,
                                             LinphoneLogLevelMessage);
      NSLog(@"[LinphoneManager] Logging service initialized at: %p",
            logService);
    }

    NSBundle *frameworkBundle = [NSBundle bundleForClass:[self class]];
    NSString *factoryPath =
        [frameworkBundle pathForResource:@"linphonerc-factory" ofType:nil];
    if (!factoryPath) {
      factoryPath = [[NSBundle mainBundle] pathForResource:@"linphonerc-factory"
                                                    ofType:nil];
    }
    NSLog(@"[LinphoneManager] Factory path: %@", factoryPath ?: @"MISSING");

    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                         NSUserDomainMask, YES);
    NSString *documentsDirectory = [paths objectAtIndex:0];
    NSString *configPath = [documentsDirectory
        stringByAppendingPathComponent:@"linphonerc_standalone"];
    NSLog(@"[LinphoneManager] Config path: %@", configPath);

    const char *c_configPath = configPath.UTF8String;
    const char *c_factoryPath = factoryPath ? factoryPath.UTF8String : NULL;

    LinphoneConfig *config = NULL;
    if (c_factoryPath != NULL) {
      NSLog(@"[LinphoneManager] Creating config with factory path...");
      config = linphone_factory_create_config_with_factory(
          factory, c_configPath, c_factoryPath);
    } else {
      NSLog(@"[LinphoneManager] Warning: Factory path missing, creating "
            @"standard config");
      config = linphone_factory_create_config(factory, c_configPath);
    }

    if (!config) {
      NSLog(@"[LinphoneManager] FATAL ERROR: Failed to create LinphoneConfig "
            @"object.");
      return;
    }
    NSLog(@"[LinphoneManager] Config created at: %p", config);

    // Match the native app's storage paths.
    [self lpConfigSetString:config
                      value:[LinphoneManager dataFile:@"linphone.db"]
                     forKey:@"uri"
                  inSection:@"storage"];
    [self lpConfigSetString:config
                      value:[LinphoneManager dataFile:@"x3dh.c25519.sqlite3"]
                     forKey:@"x3dh_db_path"
                  inSection:@"lime"];

    linphone_config_set_string(config, "sip", "linphone_specs", "groupchat");
    linphone_config_set_int(config, "app", "publish_presence", 0);
    linphone_config_set_int(config, "sip", "publish_presence", 0);
    linphone_config_set_string(config, "sip", "save_headers", "To, Diversion, Contact, X-Voicemail");
    linphone_config_set_int(config, "app", "use_callkit", 1);

    NSLog(@"[LinphoneManager] Attempting to create core with correct API "
          @"(v3)...");
    theLinphoneCore =
        linphone_factory_create_core_with_config_3(factory, config, NULL);

    if (theLinphoneCore) {
      NSLog(@"[LinphoneManager] Core created successfully at: %p",
            theLinphoneCore);

      // Disable native "delivered" IMDN — its auto-sent report crashes in
      // Imdn::onImdnMessageDelivered (SIGSEGV). Safe because delivery UI runs
      // on our own X-CANS-CTRL acks, not IMDN. "Displayed" IMDN stays on.
      LinphoneImNotifPolicy *imNotifPolicy = linphone_core_get_im_notif_policy(theLinphoneCore);
      if (imNotifPolicy) {
        linphone_im_notif_policy_set_send_imdn_delivered(imNotifPolicy, FALSE);
        linphone_im_notif_policy_set_recv_imdn_delivered(imNotifPolicy, FALSE);
      }

      linphone_core_enable_video_capture(theLinphoneCore, TRUE);
      linphone_core_enable_video_display(theLinphoneCore, TRUE);

      LinphoneVideoActivationPolicy *videoPolicy =
          linphone_factory_create_video_activation_policy(factory);
      linphone_video_activation_policy_set_automatically_initiate(videoPolicy,
                                                                  FALSE);
      linphone_video_activation_policy_set_automatically_accept(videoPolicy,
                                                                TRUE);
      linphone_core_set_video_activation_policy(theLinphoneCore, videoPolicy);
      linphone_video_activation_policy_unref(videoPolicy);
      // ==========================================================

      // Keep alive is essential for background stability
      linphone_core_enable_keep_alive(theLinphoneCore, true);

      // Ghost-call prevention: if no RTP media is received for this many seconds,
      // Linphone terminates the call with LinphoneCallError. Without this, Device B
      // stays frozen indefinitely when Device A loses its network mid-call.
      // Enforce a minimum of 30s so a persisted config with nortp_timeout=0 cannot
      // silently disable the watchdog.
      int nortpTimeout = linphone_config_get_int(linphone_core_get_config(theLinphoneCore), "rtp", "nortp_timeout", 30);
      if (nortpTimeout <= 0 || nortpTimeout > 120) nortpTimeout = 30;
      linphone_core_set_nortp_timeout(theLinphoneCore, nortpTimeout);
      NSLog(@"[LinphoneManager] nortp_timeout set to %ds — ghost call protection active.", nortpTimeout);

      // Session timers (RFC 4028): re-negotiation every 200 s keeps the signaling
      // path alive and lets both sides detect a dead peer via re-INVITE failure,
      // providing a second layer of protection on top of RTP timeout.
      linphone_core_set_session_expires_enabled(theLinphoneCore, TRUE);
      linphone_core_set_session_expires_value(theLinphoneCore, 200);
      linphone_core_set_session_expires_min_value(theLinphoneCore, 90);

      LinphoneCoreCbs *cbs = linphone_factory_create_core_cbs(factory);
      linphone_core_cbs_set_registration_state_changed(
          cbs, linphone_iphone_registration_state);
      linphone_core_cbs_set_global_state_changed(
          cbs, linphone_iphone_global_state_changed);
      linphone_core_cbs_set_authentication_requested(
          cbs, linphone_iphone_popup_password_request);
      linphone_core_cbs_set_user_data(cbs, (__bridge void *)(self));
      linphone_core_cbs_set_call_state_changed(cbs, linphone_iphone_call_state);
      linphone_core_cbs_set_audio_device_changed(cbs, linphone_iphone_audio_device_changed);
      linphone_core_cbs_set_audio_devices_list_updated(cbs, linphone_iphone_audio_devices_list_updated);
      linphone_core_cbs_set_message_received(cbs, linphone_iphone_message_received);
      linphone_core_cbs_set_info_received(cbs, linphone_iphone_info_received);
      linphone_core_cbs_set_chat_room_state_changed(cbs, linphone_iphone_chat_room_state_changed);

      linphone_core_add_callbacks(theLinphoneCore, cbs);

      // Publish SIP User-Agent so FreeSwitch (and other proxies) log a
      // recognizable client instead of "unknown". Format: "CANSCall/<version>(<build>)".
      // Reads from the app's main bundle, not the framework bundle.
      NSString *appDisplayName = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"];
      if (appDisplayName.length == 0) {
        appDisplayName = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"];
      }
      if (appDisplayName.length == 0) appDisplayName = @"CANSCall";
      NSString *shortVersion = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0";
      NSString *buildNumber = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"0";
      NSString *uaVersion = [NSString stringWithFormat:@"%@(%@)", shortVersion, buildNumber];
      linphone_core_set_user_agent(theLinphoneCore, appDisplayName.UTF8String, uaVersion.UTF8String);
      NSLog(@"[LinphoneManager] SIP User-Agent set: %@/%@", appDisplayName, uaVersion);

      NSLog(@"[LinphoneManager] Starting core...");
      linphone_core_start(theLinphoneCore);

      // Suppress Linphone's internal ring player so CallKit can ring natively.
      // Without this, Linphone activates AVAudioSession before CallKit's
      // provider:didActivate: fires, muting the system ringtone.
      // This must be called every launch (including VoIP push wakeup before JS loads)
      // because JS's setUseDeviceRingtone() is never called in the killed-state path.
      linphone_core_set_ring(theLinphoneCore, NULL);
      NSLog(@"[LinphoneManager] Ring player suppressed — CallKit will ring natively.");

      // Enable vibration for incoming calls in case the app is in a non-CallKit
      // foreground state where Linphone manages its own ringing.
      linphone_core_enable_vibration_on_incoming_call(theLinphoneCore, true);

      NSLog(@"[LinphoneManager] Core started — iterate handled by IosPlatformHelpers.");

      // Wire up Swift CallManager so callByCallId and onCallStateChanged work.
      // CallManager is internal (@objc but not public) so we call through CansBase.
      [CansBase wireCallManagerCore:theLinphoneCore];
      NSLog(@"[LinphoneManager] CansBase.wireCallManagerCore called — CallManager.lc is now set.");

      // Drain any VoIP push callId that arrived before the core was ready.
      if (_pendingVoIPCallId.length) {
        NSString *pendingId = _pendingVoIPCallId;
        _pendingVoIPCallId = nil;
        NSLog(@"[LinphoneManager] createLinphoneCore: processing deferred VoIP push callId=%@", pendingId);
        [self processPushNotification:pendingId];
      }
    } else {
      NSLog(@"[LinphoneManager] FATAL ERROR: "
            @"linphone_factory_create_core_with_config returned NULL!");
    }

    if (config)
      linphone_config_unref(config);
  });
}

+ (LinphoneCore *)getLc {
  return theLinphoneCore;
}

- (void)onRegister:(LinphoneCore *)lc
               cfg:(LinphoneProxyConfig *)cfg
             state:(LinphoneRegistrationState)state
           message:(const char *)cmessage {
  NSLog(@"[LinphoneManager] onRegister state: %s, message: %s",
        linphone_registration_state_to_string(state), cmessage ?: "");

  // cfg can be NULL when called from authentication_requested callback
  // (e.g. during sign-out deregistration). Guard before dereferencing.
  LinphoneReason reason = cfg ? linphone_proxy_config_get_error(cfg) : LinphoneReasonNone;
  NSString *errorMessage = @"";

  if (state == LinphoneRegistrationFailed) {
    switch (reason) {
    case LinphoneReasonBadCredentials:
      errorMessage = @"Bad credentials, check your account settings";
      break;
    case LinphoneReasonNoResponse:
      errorMessage = @"No response received from remote";
      break;
    case LinphoneReasonIOError:
      errorMessage =
          @"Cannot reach the server. Check your internet connection.";
      break;
    case LinphoneReasonUnauthorized:
      errorMessage = @"Operation is unauthorized";
      break;
    case LinphoneReasonNotFound:
      errorMessage = @"User not found on the server";
      break;
    default:
      errorMessage = [NSString
          stringWithUTF8String:cmessage ?: "Unknown registration error"];
      break;
    }
    NSLog(@"[LinphoneManager] Registration FAILED with reason: %d (%@)", reason,
          errorMessage);
  }

  NSMutableDictionary *dict = [@{
    @"state" : @(state),
    @"reason" : @(reason),
    @"message" : errorMessage
        ?: (cmessage ? [NSString stringWithUTF8String:cmessage] : @"")
  } mutableCopy];

  // `username@domain` of the account this state belongs to (no port), so the host can tell
  // which account finished unregistering. Absent when cfg is NULL.
  const LinphoneAddress *identityAddr = cfg ? linphone_proxy_config_get_identity_address(cfg) : NULL;
  const char *identityUser = identityAddr ? linphone_address_get_username(identityAddr) : NULL;
  const char *identityDomain = identityAddr ? linphone_address_get_domain(identityAddr) : NULL;
  if (identityUser && identityDomain && identityUser[0] != '\0' && identityDomain[0] != '\0') {
    dict[@"identity"] = [NSString stringWithFormat:@"%s@%s", identityUser, identityDomain];
  }

  [NSNotificationCenter.defaultCenter
      postNotificationName:kLinphoneRegistrationUpdate
                    object:self
                  userInfo:dict];

  [self handleRegistrationForPendingRemoval:dict[@"identity"] state:state];

  // Mirror Android onAccountRegistrationStateChanged: if registration succeeded
  // but FCM push params are missing, ask NativeModuleiOS to inject the token.
  if (state == LinphoneRegistrationOk) {
    LinphoneAccount *acc = linphone_core_get_default_account(lc);
    if (acc) {
      const char *cp = linphone_account_params_get_contact_uri_parameters(
          linphone_account_get_params(acc));
      NSString *cpStr = cp ? [NSString stringWithUTF8String:cp] : @"";
      // "pn-provider=apns" is the reliable indicator that VoIP APNs push is registered.
      // Do NOT check "pn-param=<bundleId>" — the actual pn-param includes the Apple Team ID
      BOOL hasVoIPAPNs = [cpStr containsString:@"pn-provider=apns"];
      if (!hasVoIPAPNs) {
        NSLog(@"[LinphoneManager] Registration OK — VoIP APNs push not set, requesting FCM injection");
        dispatch_async(dispatch_get_main_queue(), ^{
          [[NSNotificationCenter defaultCenter]
              postNotificationName:@"CansInjectFCMToken"
                            object:nil];
        });
      }
    }
  }
}

static void linphone_iphone_registration_state(LinphoneCore *lc,
                                               LinphoneProxyConfig *cfg,
                                               LinphoneRegistrationState state,
                                               const char *message) {
  LinphoneManager *manager =
      (__bridge LinphoneManager *)linphone_core_cbs_get_user_data(
          linphone_core_get_current_callbacks(lc));
  [manager onRegister:lc cfg:cfg state:state message:message];
}

static void linphone_iphone_global_state_changed(LinphoneCore *lc,
                                                 LinphoneGlobalState state,
                                                 const char *message) {
  NSLog(@"[LinphoneManager] Global state changed: %d (%s)", state,
        message ?: "");
}

static void linphone_iphone_popup_password_request(LinphoneCore *lc,
                                                   LinphoneAuthInfo *auth_info,
                                                   LinphoneAuthMethod method) {
  const char *username = linphone_auth_info_get_username(auth_info);
  const char *domain = linphone_auth_info_get_domain(auth_info);
  NSLog(@"[LinphoneManager] Authentication requested (password rejected) for "
        @"%s@%s",
        username, domain);

  // In a bridge context, we notify the JS layer that authentication failed
  LinphoneManager *manager =
      (__bridge LinphoneManager *)linphone_core_cbs_get_user_data(
          linphone_core_get_current_callbacks(lc));
  [manager onRegister:lc
                  cfg:NULL
                state:LinphoneRegistrationFailed
              message:"Bad Credentials/Authentication Requested"];
}

- (NSString *)md5:(NSString *)input {
  const char *cStr = [input UTF8String];
  unsigned char digest[16];
  CC_MD5(cStr, (CC_LONG)strlen(cStr), digest);
  NSMutableString *output = [NSMutableString stringWithCapacity:32];
  for (int i = 0; i < 16; i++)
    [output appendFormat:@"%02x", digest[i]];
  return output;
}

- (void)registerSipWithUsername:(NSString *)username
                       password:(NSString *)password
                         domain:(NSString *)domain
                      transport:(NSString *)transport {
  NSLog(@"[LinphoneManager] Incoming Register Request (Modern API): "
        @"username=%@, domain=%@, transport=%@",
        username, domain, transport);

  dispatch_async(dispatch_get_main_queue(), ^{
    if (!theLinphoneCore) {
      NSLog(@"[LinphoneManager] CRITICAL: Cannot register, theLinphoneCore is NULL. Attempting to initialize...");
      [self createLinphoneCore];
      // We can't proceed immediately because createLinphoneCore is async on main queue
      return;
    }

    NSLog(@"[LinphoneManager] Starting Modern Account Registration on Main "
          @"Thread");

    // 1. Create Account Params
    LinphoneAccountParams *params =
        linphone_core_create_account_params(theLinphoneCore);

    // 2. Set Identity (sip:user@domain)
    NSString *identityStr =
        [NSString stringWithFormat:@"sip:%@@%@", username, domain];
    LinphoneAddress *identity = linphone_address_new(identityStr.UTF8String);
    if (!identity) {
      NSLog(@"[LinphoneManager] FAILED: Could not create identity address: %@",
            identityStr);
      linphone_account_params_unref(params);
      return;
    }
    linphone_account_params_set_identity_address(params, identity);
    NSLog(@"[LinphoneManager] Identity set: %@", identityStr);

    // 3. Set Server Address (sip:domain)
    LinphoneAddress *server = linphone_address_new(
        [NSString stringWithFormat:@"sip:%@", domain].UTF8String);
    if (server) {
      linphone_account_params_set_server_address(params, server);
      NSLog(@"[LinphoneManager] Server address set: %@", domain);
      linphone_address_unref(server);
    }

    // 4. Handle Transport
    LinphoneTransportType transportType = LinphoneTransportUdp;
    NSString *tStr = [transport lowercaseString];
    if ([tStr isEqualToString:@"tcp"])
      transportType = LinphoneTransportTcp;
    else if ([tStr isEqualToString:@"tls"])
      transportType = LinphoneTransportTls;

    linphone_account_params_set_transport(params, transportType);
    linphone_account_params_enable_register(params, TRUE);
    linphone_account_params_set_contact_uri_parameters(params, "app-login-type=sip");

    // 5. Create Auth Info
    NSString *host = domain;
    if ([domain containsString:@":"]) {
      host = [domain componentsSeparatedByString:@":"][0];
    }

    LinphoneAuthInfo *info =
        linphone_auth_info_new(username.UTF8String, NULL, password.UTF8String,
                               NULL, NULL, host.UTF8String);
    if (info) {
      linphone_core_add_auth_info(theLinphoneCore, info);
      NSLog(@"[LinphoneManager] Auth info added for user: %@, realm: %@",
            username, host);
      linphone_auth_info_unref(info);
    }

    // 6. Create and Add Account
    LinphoneAccount *account =
        linphone_core_create_account(theLinphoneCore, params);
    if (account) {
      linphone_core_add_account(theLinphoneCore, account);
      linphone_core_set_default_account(theLinphoneCore, account);
      NSLog(@"[LinphoneManager] SUCCESS: Modern Account created and set as "
            @"default");
    } else {
      NSLog(@"[LinphoneManager] FAILED: Could not create account from params");
    }

    // Clean up
    linphone_address_unref(identity);
    linphone_account_params_unref(params);
  });
}

- (NSString *)accountList {
  if (!theLinphoneCore) return @"[]";
  NSMutableArray *usernames = [NSMutableArray array];
  const bctbx_list_t *accounts = linphone_core_get_account_list(theLinphoneCore);
  for (const bctbx_list_t *it = accounts; it != NULL; it = it->next) {
    LinphoneAccount *acc = (LinphoneAccount *)it->data;
    const LinphoneAddress *addr = linphone_account_params_get_identity_address(
        linphone_account_get_params(acc));
    const char *user = addr ? linphone_address_get_username(addr) : NULL;
    [usernames addObject:user ? [NSString stringWithUTF8String:user] : @""];
  }
  NSData *data = [NSJSONSerialization dataWithJSONObject:usernames options:0 error:nil];
  return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[]";
}

/// Posts kLinphoneAccountRemovalSettled for `identityNS`. Main thread.
- (void)postAccountRemovalSettled:(NSString *)identityNS cleared:(BOOL)cleared {
  [NSNotificationCenter.defaultCenter
      postNotificationName:kLinphoneAccountRemovalSettled
                    object:self
                  userInfo:@{@"identity" : identityNS, @"state" : cleared ? @"CLEARED" : @"FAIL"}];
}

/// Removes `account` (unregistering first if `unregisters`, auth kept for the 401); posts kLinphoneAccountRemovalSettled. Main thread.
- (void)removeAccountNow:(LinphoneAccount *)account
                identity:(NSString *)identityNS
                username:(NSString *)usernameNS
                  domain:(NSString *)domainNS
             unregisters:(BOOL)unregisters {
  linphone_core_remove_account(theLinphoneCore, account);
  NSLog(@"[CansConnect] Removed account %@ (%@)", identityNS,
        unregisters ? @"unregister in flight" : @"was not registered");

  void (^finish)(void) = ^{
    if (theLinphoneCore) {
      const LinphoneAuthInfo *ai = linphone_core_find_auth_info(
          theLinphoneCore, NULL, [usernameNS UTF8String], [domainNS UTF8String]);
      if (ai) {
        linphone_core_remove_auth_info(theLinphoneCore, ai);
        NSLog(@"[CansConnect] Auth info removed for %@", identityNS);
      }
    }
    [self->_accountsUnregistering removeObject:identityNS];
    BOOL cleared = [self->_accountsClearedAfterRemoval containsObject:identityNS];
    [self->_accountsClearedAfterRemoval removeObject:identityNS];
    [self postAccountRemovalSettled:identityNS cleared:cleared];
  };

  if (unregisters) {
    if (!_accountsUnregistering) _accountsUnregistering = [NSMutableSet set];
    [_accountsUnregistering addObject:identityNS];
    [_accountsClearedAfterRemoval removeObject:identityNS];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAccountRemovalAuthGraceSec * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), finish);
  } else {
    finish();
  }
}

/// Removes an account held back by removeAccountAtIndex: (REGISTER in flight). Main thread.
- (void)removePendingAccount:(NSString *)identityNS {
  NSValue *value = _accountsPendingRemoval[identityNS];
  if (!value) return;
  [_accountsPendingRemoval removeObjectForKey:identityNS];
  LinphoneAccount *account = (LinphoneAccount *)value.pointerValue;
  NSRange at = [identityNS rangeOfString:@"@" options:NSBackwardsSearch];
  BOOL inCore = NO;
  if (theLinphoneCore) {
    for (const bctbx_list_t *it = linphone_core_get_account_list(theLinphoneCore); it; it = it->next) {
      if (it->data == account) { inCore = YES; break; }
    }
  }
  if (inCore && at.location != NSNotFound) {
    BOOL registered = linphone_account_get_state(account) == LinphoneRegistrationOk ||
                      linphone_account_get_state(account) == LinphoneRegistrationProgress ||
                      linphone_account_get_state(account) == LinphoneRegistrationRefreshing;
    [self removeAccountNow:account
                  identity:identityNS
                  username:[identityNS substringToIndex:at.location]
                    domain:[identityNS substringFromIndex:at.location + 1]
               unregisters:registered];
  } else {
    // Already gone from the core (or the core is gone): nothing to unregister, but a host
    // waiting for the settled notification must still get one.
    NSLog(@"[CansConnect] %@ no longer in the core, removal settled FAIL", identityNS);
    [_accountsClearedAfterRemoval removeObject:identityNS];
    [self postAccountRemovalSettled:identityNS cleared:NO];
  }
  linphone_account_unref(account);
}

/// From onRegister: a REGISTER held back by removeAccountAtIndex: has ended (remove now, Linphone
/// then unregisters an Ok account), or a removed account's unregister ended Cleared.
- (void)handleRegistrationForPendingRemoval:(NSString *)identityNS
                                      state:(LinphoneRegistrationState)state {
  if (![identityNS isKindOfClass:[NSString class]] || identityNS.length == 0) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    // Only for an account being removed: a Cleared from any other account (register disabled,
    // a late Cleared after the grace) must not mark a later removal of the same identity CLEARED.
    if (state == LinphoneRegistrationCleared &&
        (self->_accountsPendingRemoval[identityNS] || [self->_accountsUnregistering containsObject:identityNS])) {
      if (!self->_accountsClearedAfterRemoval) self->_accountsClearedAfterRemoval = [NSMutableSet set];
      [self->_accountsClearedAfterRemoval addObject:identityNS];
    }
    if (!self->_accountsPendingRemoval[identityNS]) return;
    if (state == LinphoneRegistrationOk || state == LinphoneRegistrationFailed ||
        state == LinphoneRegistrationCleared) {
      // Out of the Core callback (dispatch_async): the Core isn't mutated from inside it.
      [self removePendingAccount:identityNS];
    }
  });
}

- (void)removeAccountAtIndex:(NSInteger)index {
  // All Linphone core mutations must run on the main thread — matches the
  // pattern used by setDefaultAccount: and setDefaultAccountSync:. Guards against
  // race conditions if called from a background thread (framework consumers
  // outside the RN bridge default main-queue may hit this).
  void (^work)(void) = ^{
    if (!theLinphoneCore) {
      NSLog(@"[CansConnect] removeAccountAtIndex: aborted — theLinphoneCore is nil");
      return;
    }
    const bctbx_list_t *accounts =
        linphone_core_get_account_list(theLinphoneCore);
    NSInteger currentIndex = 0;

    for (const bctbx_list_t *it = accounts; it != NULL; it = it->next) {
      if (currentIndex == index) {
        LinphoneAccount *account = (LinphoneAccount *)it->data;
        const LinphoneAccountParams *params =
            linphone_account_get_params(account);
        const LinphoneAddress *identity =
            linphone_account_params_get_identity_address(params);

        NSString *usernameNS = nil;
        NSString *domainNS = nil;
        if (identity) {
          const char *u = linphone_address_get_username(identity);
          const char *d = linphone_address_get_domain(identity);
          if (u) usernameNS = [NSString stringWithUTF8String:u];
          if (d) domainNS = [NSString stringWithUTF8String:d];
        }

        // The stored sign-in `user` only; token and domain UUID remain unchanged. It is keyed by
        // `<extension>@<sign-in domain>`, which the identity can't rebuild, so the store looks up
        // the sign-in address recorded for this identity and removes that user alone.
        if (usernameNS.length > 0 && domainNS.length > 0) {
          CANSSignInUserStore *signInUserStore =
              [[CANSSignInUserStore alloc] initWithDefaults:[NSUserDefaults standardUserDefaults]];
          NSString *identityAddress = [NSString stringWithFormat:@"%@@%@", usernameNS, domainNS];
          // Read the sign-in address first (keys the API URL), then remove now so a quick re-sign-in keeps its new URL.
          NSString *signInAddress = [signInUserStore signInAddressForIdentityAddress:identityAddress];
          [[NSUserDefaults standardUserDefaults]
              removeObjectForKey:[kCANSApiLoginURLKeyPrefix
                                     stringByAppendingString:signInAddress ?: identityAddress]];
          [signInUserStore removeSignInDataForIdentityAddress:identityAddress];
        }

        if (usernameNS.length == 0 || domainNS.length == 0) {
          linphone_core_remove_account(theLinphoneCore, account);
          NSLog(@"[CansConnect] Removed account at index: %ld (no identity)", (long)index);
          break;
        }
        NSString *identityNS = [NSString stringWithFormat:@"%@@%@", usernameNS, domainNS];
        LinphoneRegistrationState regState = linphone_account_get_state(account);
        BOOL registerEnabled = linphone_account_params_get_register_enabled(params);

        if (registerEnabled && (regState == LinphoneRegistrationProgress ||
                                regState == LinphoneRegistrationRefreshing)) {
          // Removing an account while its REGISTER is in flight sends no unregister: the
          // REGISTER ends Ok and the server keeps the registration (seen on Android, SIT). Hold
          // the removal until that REGISTER ends (handleRegistrationForPendingRemoval:), or the
          // timeout below. Same as Android CansCenter.removeAccount.
          if (!self->_accountsPendingRemoval) self->_accountsPendingRemoval = [NSMutableDictionary dictionary];
          if (self->_accountsPendingRemoval[identityNS]) break;
          linphone_account_ref(account);
          // This NSValue object identifies this removal: the timers below act only while it is
          // still the pending entry, never on a later removal of the same identity.
          NSValue *pending = [NSValue valueWithPointer:account];
          self->_accountsPendingRemoval[identityNS] = pending;
          NSLog(@"[CansConnect] %@ is registering, removal waits for it to end", identityNS);
          dispatch_after(
              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAccountRemovalRegisteringTimeoutSec * NSEC_PER_SEC)),
              dispatch_get_main_queue(), ^{
                if (self->_accountsPendingRemoval[identityNS] != pending) return;
                // Removing it mid-REGISTER sends no unregister. Disable register first, which
                // sends one (as Android CansCenter.unregisterForRemoval), keeping the auth info
                // for the server's challenge; Cleared then removes it (handleRegistration...),
                // otherwise the grace below does. Main queue, outside any Core callback.
                if (theLinphoneCore &&
                    linphone_account_params_get_register_enabled(linphone_account_get_params(account))) {
                  NSLog(@"[CansConnect] %@ still registering after %.0f s, unregistering before removal",
                        identityNS, kAccountRemovalRegisteringTimeoutSec);
                  LinphoneAccountParams *off = linphone_account_params_clone(linphone_account_get_params(account));
                  linphone_account_params_enable_register(off, FALSE);
                  linphone_account_set_params(account, off);
                  linphone_account_params_unref(off);
                  dispatch_after(
                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAccountRemovalAuthGraceSec * NSEC_PER_SEC)),
                      dispatch_get_main_queue(), ^{
                        if (self->_accountsPendingRemoval[identityNS] != pending) return;
                        NSLog(@"[CansConnect] %@ no unregister result, removing anyway", identityNS);
                        [self removePendingAccount:identityNS];
                      });
                  return;
                }
                NSLog(@"[CansConnect] %@ still registering after %.0f s, removing anyway",
                      identityNS, kAccountRemovalRegisteringTimeoutSec);
                [self removePendingAccount:identityNS];
              });
          break;
        }

        BOOL isRegistered = registerEnabled && regState == LinphoneRegistrationOk;
        [self removeAccountNow:account identity:identityNS username:usernameNS domain:domainNS
                  unregisters:isRegistered];
        break;
      }
      currentIndex++;
    }
  };

  // Execute synchronously if already on main to preserve caller's sequencing
  // expectations; dispatch to main otherwise.
  if ([NSThread isMainThread]) {
    work();
  } else {
    dispatch_async(dispatch_get_main_queue(), work);
  }
}



// ==========================================
- (void)setDefaultAccountSync:(NSInteger)index phoneNumber:(NSString *)phoneNumber {
    const bctbx_list_t *accounts = linphone_core_get_account_list(theLinphoneCore);
    LinphoneAccount *acc = (LinphoneAccount *)bctbx_list_nth_data(accounts, (int)index);
    if (acc) {
        const LinphoneAddress *addr = linphone_account_params_get_identity_address(linphone_account_get_params(acc));
        if (addr) {
            NSString *username = [NSString stringWithUTF8String:linphone_address_get_username(addr)];
            if ([username isEqualToString:phoneNumber]) {
                linphone_core_set_default_account(theLinphoneCore, acc);
                NSLog(@"[LinphoneManager] setDefaultAccountSync: %@", phoneNumber);
            }
        }
    }
}

- (void)setDefaultAccount:(NSInteger)index phoneNumber:(NSString *)phoneNumber {
    if (!theLinphoneCore) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self setDefaultAccountSync:index phoneNumber:phoneNumber];
    });
}
- (NSString *)updateCurrentLoginTypeFromAccount {
  if (!theLinphoneCore) return @"";

  LinphoneAccount *defaultAccount = linphone_core_get_default_account(theLinphoneCore);
  if (defaultAccount) {
    LinphoneAccountParams *params = (LinphoneAccountParams *)linphone_account_get_params(defaultAccount);
    const char *contactParams = linphone_account_params_get_contact_uri_parameters(params);

    NSString *type = @"";
    if (contactParams) {
      NSString *paramsStr = [NSString stringWithUTF8String:contactParams];
      NSArray *parts = [paramsStr componentsSeparatedByString:@";"];
      for (NSString *part in parts) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([trimmed hasPrefix:@"app-login-type="]) {
          type = [[trimmed componentsSeparatedByString:@"="] lastObject];
          break;
        }
      }
    }

    NSLog(@"[LinphoneManager] updateCurrentLoginTypeFromAccount: type=%@", type);
    return type;
  }
  return @"";
}

// MARK: - Call Management & History
// ==========================================

- (void)startCall:(NSString *)phoneNumber {
  NSLog(@"[LinphoneManager] 📞 กำลังเตรียมโทรหา: %@", phoneNumber);

  if (!theLinphoneCore) {
    return;
  }

  LinphoneAddress *address =
      linphone_core_interpret_url(theLinphoneCore, [phoneNumber UTF8String]);
  if (!address) {
    return;
  }

  // Route through CallManager (via CansBase) so CallKit receives a CXStartCallAction.
  // CallKit then fires provider(_:didActivate:audioSession:) → activateAudioSession(true).
  // Without this, Linphone's audio pipeline never starts and the call is silent.
  CansBase *cansBase = [CansBase new];
  [cansBase startCallWithAddr:(void *)address isSas:NO];
  linphone_address_unref(address);
}

- (NSInteger)callsCount {
  if (!theLinphoneCore)
    return 0;
  return bctbx_list_size(linphone_core_get_calls(theLinphoneCore));
}

- (NSString *)convertCallStateToString:(LinphoneCallState)state {
  switch (state) {
  case LinphoneCallIdle:
    return @"Idle";
  case LinphoneCallIncomingReceived:
  case LinphoneCallIncomingEarlyMedia:
    return @"IncomingCall";
  case LinphoneCallOutgoingInit:
    return @"CallOutgoing";
  case LinphoneCallOutgoingProgress:
    return @"StartCall";
  case LinphoneCallOutgoingRinging:
    return @"StartCall";
  case LinphoneCallOutgoingEarlyMedia:
    return @"StartCall";
  case LinphoneCallConnected:
    return @"Connected";
  case LinphoneCallStreamsRunning:
  // Still talking while the call is re-negotiated (camera on/off, after a split), like Android.
  case LinphoneCallUpdating:
  case LinphoneCallUpdatedByRemote:
    return @"StreamsRunning";
  case LinphoneCallPausing:
    return @"Pause";
  case LinphoneCallPaused:
    return @"Pause";
  case LinphoneCallPausedByRemote:
    return @"Pause";
  case LinphoneCallResuming:
    return @"Resuming";
  case LinphoneCallError:
    return @"Error";
  case LinphoneCallEnd:
    return @"CallEnd";
  case LinphoneCallReleased:
    return @"CallEnd";
  default:
    return @"Unknown";
  }
}

- (NSString *)getCallingLogsJSON {
  if (!theLinphoneCore)
    return @"[]";
  NSMutableArray *logs = [NSMutableArray array];
  const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);

  for (const bctbx_list_t *it = calls; it != NULL; it = it->next) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    const LinphoneAddress *addr = linphone_call_get_remote_address(call);
    NSString *phone =
        addr
            ? [NSString stringWithUTF8String:linphone_address_get_username(addr)
                                                 ?: ""]
            : @"";
    NSString *name =
        addr ? [NSString
                   stringWithUTF8String:linphone_address_get_display_name(addr)
                                            ?: ""]
             : @"";
    int duration = linphone_call_get_duration(call);
    LinphoneCallState state = linphone_call_get_state(call);
    BOOL isPaused =
        (state == LinphoneCallPaused || state == LinphoneCallPausing ||
         state == LinphoneCallPausedByRemote);
    NSString *jsState = [self convertCallStateToString:state];

    [logs addObject:@{
      @"callID" : phone,
      @"phoneNumber" : phone,
      @"name" : name,
      @"isPaused" : isPaused ? @YES : @NO,
      @"duration" : [@(duration) stringValue],
      @"status" : jsState ? jsState : @"Unknown"
    }];
  }
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:logs
                                                     options:0
                                                       error:nil];
  return jsonData ? [[NSString alloc] initWithData:jsonData
                                          encoding:NSUTF8StringEncoding]
                   : @"[]";
}

- (NSString *)getHistoryCallLogsJSON {
    if (!theLinphoneCore) return @"[]";
    NSMutableArray *logs = [NSMutableArray array];
    const bctbx_list_t *history = linphone_core_get_call_logs(theLinphoneCore);

    for (const bctbx_list_t *it = history; it != NULL; it = it->next) {
        LinphoneCallLog *log = (LinphoneCallLog *)it->data;
        const LinphoneAddress *addr = linphone_call_log_get_remote_address(log);
        NSString *phone = addr ? [NSString stringWithUTF8String:linphone_address_get_username(addr) ?: ""] : @"";
        NSString *name = addr ? [NSString stringWithUTF8String:linphone_address_get_display_name(addr) ?: ""] : @"";

        [logs addObject:@{
            @"callID": linphone_call_log_get_call_id(log) ? [NSString stringWithUTF8String:linphone_call_log_get_call_id(log)] : @"",
            @"phoneNumber": phone,
            @"name": name,
            @"duration": [@(linphone_call_log_get_duration(log)) stringValue],
            @"status": [self convertCallStateToString:(LinphoneCallState)linphone_call_log_get_status(log)] ?: @"Unknown",
            @"timestamp": @(linphone_call_log_get_start_date(log))
        }];
    }

    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:logs options:0 error:nil];
    return jsonData ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] : @"[]";
}

- (NSString *)getMissedCallLogsJSON {
    if (!theLinphoneCore) return @"[]";
    NSMutableArray *logs = [NSMutableArray array];
    const bctbx_list_t *history = linphone_core_get_call_logs(theLinphoneCore);

    for (const bctbx_list_t *it = history; it != NULL; it = it->next) {
        LinphoneCallLog *log = (LinphoneCallLog *)it->data;
        if (linphone_call_log_get_status(log) == LinphoneCallMissed) {
            const LinphoneAddress *addr = linphone_call_log_get_remote_address(log);
            NSString *phone = addr ? [NSString stringWithUTF8String:linphone_address_get_username(addr) ?: ""] : @"";
            NSString *name = addr ? [NSString stringWithUTF8String:linphone_address_get_display_name(addr) ?: ""] : @"";

            [logs addObject:@{
                @"callID": linphone_call_log_get_call_id(log) ? [NSString stringWithUTF8String:linphone_call_log_get_call_id(log)] : @"",
                @"phoneNumber": phone,
                @"name": name,
                @"duration": [@(linphone_call_log_get_duration(log)) stringValue],
                @"status": @"MissCall",
                @"timestamp": @(linphone_call_log_get_start_date(log))
            }];
        }
    }

    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:logs options:0 error:nil];
    return jsonData ? [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] : @"[]";
}

- (NSString *)lastOutgoingCallLog {
    if (!theLinphoneCore) return @"";
    LinphoneCallLog *log = linphone_core_get_last_outgoing_call_log(theLinphoneCore);
    if (!log) return @"";
    const LinphoneAddress *addr = linphone_call_log_get_remote_address(log);
    if (!addr) return @"";
    const char *username = linphone_address_get_username(addr);
    return username ? [NSString stringWithUTF8String:username] : @"";
}

- (void)hangUp {
  if (!theLinphoneCore) return;
  SplitProbeFollow(@"HANGUP"); // [SPLIT] TEMP
  // A paused call is never the current call, so with only a held call left (e.g. the
  // added call failed and the first one stayed on hold) hang-up did nothing. Fall back
  // to the call that's left. With more calls and no current one, end the one that is talking,
  // and only if there is exactly one: calls[0] may not be the call on screen.
  LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
  if (!call && linphone_core_get_calls_nb(theLinphoneCore) == 1) {
    const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
    if (calls) call = (LinphoneCall *)calls->data;
  } else if (!call) {
    int talking = 0;
    for (const bctbx_list_t *it = linphone_core_get_calls(theLinphoneCore); it != NULL; it = it->next) {
      if (linphone_call_get_state((LinphoneCall *)it->data) != LinphoneCallStateStreamsRunning) continue;
      call = (LinphoneCall *)it->data;
      talking++;
    }
    if (talking != 1) call = NULL;
  }
  if (call)
    linphone_call_terminate(call);
}

- (void)hangUpAll {
  if (!theLinphoneCore) return;
  SplitProbeFollow(@"HANGUP-ALL"); // [SPLIT] TEMP
  [self finishPendingSplit:NO];
  _resumeToken++;
  linphone_core_terminate_all_calls(theLinphoneCore);
}

- (void)terminateAllCalls {
    [self hangUpAll];
}

- (void)terminateCallAtIndex:(NSInteger)index phoneNumber:(NSString *)phone {
  SplitProbeFollow([NSString stringWithFormat:@"ROW-HANGUP index=%ld phone=%@", (long)index, phone]); // [SPLIT] TEMP
  const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
  for (const bctbx_list_t *it = calls; it != NULL; it = it->next) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    const LinphoneAddress *addr = linphone_call_get_remote_address(call);
    if (addr &&
        [[NSString stringWithUTF8String:linphone_address_get_username(addr)
                                            ?: ""] isEqualToString:phone]) {
      LinphoneStatus probeStatus = linphone_call_terminate(call); // [SPLIT] TEMP
      SplitProbeWrite([NSString stringWithFormat:@"ROW-HANGUP matched, terminate=%d", probeStatus]); // [SPLIT] TEMP
      break;
    }
  }
}

- (void)resumeCallAtIndex:(NSInteger)index phoneNumber:(NSString *)phone {
  SplitProbeFollow([NSString stringWithFormat:@"RESUME index=%ld phone=%@", (long)index, phone]); // [SPLIT] TEMP
  if (!theLinphoneCore) return;
  const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
  for (const bctbx_list_t *it = calls; it != NULL; it = it->next) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    const LinphoneAddress *addr = linphone_call_get_remote_address(call);
    if (addr &&
        [[NSString stringWithUTF8String:linphone_address_get_username(addr)
                                            ?: ""] isEqualToString:phone]) {
      [self resumeCall:call];
      break;
    }
  }
}

// Linphone's resume only pauses the current, settled call. Right after a split there's no current call,
// so resuming leaves two calls talking (no audio, or an abort opening the mic twice in ms_au_read_new).
// So wait for the others to settle, pause any non-current talking call, then resume. Latest request wins.
- (void)resumeCall:(LinphoneCall *)call {
  NSUInteger token = ++_resumeToken;
  linphone_call_ref(call);
  PollOnMain(kResumeWaitPolls, ^BOOL(BOOL timedOut) {
    if (self->_resumeToken != token || !theLinphoneCore) {
      linphone_call_unref(call);
      return YES;
    }
    if ([self freeMicrophoneForCall:call]) {
      linphone_call_resume(call);
    } else if (timedOut) {
      // A held call is better than a crash.
      NSLog(@"[Conference] resume skipped: another call still uses the microphone");
      SplitProbeDump(@"RESUME timed out"); // [SPLIT] TEMP
    } else {
      return NO;
    }
    linphone_call_unref(call);
    return YES;
  });
}

// YES when `call` can be resumed now. Otherwise asks the call in the way to pause, once it has settled.
- (BOOL)freeMicrophoneForCall:(LinphoneCall *)call {
  LinphoneCall *current = linphone_core_get_current_call(theLinphoneCore);
  LinphoneCall *talking = NULL;
  for (const bctbx_list_t *it = linphone_core_get_calls(theLinphoneCore); it != NULL; it = it->next) {
    LinphoneCall *other = (LinphoneCall *)it->data;
    if (other == call || linphone_call_get_conference(other)) continue;
    LinphoneCallState state = linphone_call_get_state(other);
    if ([self isChangingState:state]) return NO;
    if (state == LinphoneCallStateStreamsRunning && other != current) talking = other;
  }
  if (!talking) return YES;
  linphone_call_pause(talking);
  return NO;
}

- (BOOL)isChangingState:(LinphoneCallState)state {
  return state == LinphoneCallStateResuming || state == LinphoneCallStatePausing ||
         state == LinphoneCallStateUpdating || state == LinphoneCallStateUpdatedByRemote;
}

- (int)getDurationTime {
  LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
  return call ? linphone_call_get_duration(call) : 0;
}

- (int)getDurationByAddress:(NSString *)address {
  const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
  for (const bctbx_list_t *it = calls; it != NULL; it = it->next) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    const LinphoneAddress *addr = linphone_call_get_remote_address(call);
    if (addr &&
        [[NSString stringWithUTF8String:linphone_address_get_username(addr)
                                            ?: ""] isEqualToString:address]) {
      return linphone_call_get_duration(call);
    }
  }
  return 0;
}

- (BOOL)isInConference {
  if (!theLinphoneCore) return NO;
  LinphoneConference *conf = linphone_core_get_conference(theLinphoneCore);
  if (!conf) return NO;
  LinphoneConferenceState state = linphone_conference_get_state(conf);
  if (state == LinphoneConferenceStateTerminationPending ||
      state == LinphoneConferenceStateTerminated ||
      state == LinphoneConferenceStateTerminationFailed ||
      state == LinphoneConferenceStateDeleted) {
    return NO;
  }
  return linphone_conference_get_participant_count(conf) > 0;
}

- (void)pauseCallAtIndex:(NSInteger)index phoneNumber:(NSString *)phone {
  if (!theLinphoneCore) return;
  const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
  LinphoneCall *call = (LinphoneCall *)bctbx_list_nth_data(calls, (int)index);
  if (call) linphone_call_pause(call);
}

// Merge all calls into one locally hosted, audio-only conference, like Android
// (CansCenter.mergeCallsIntoConference + CansUtils.createGroupCall). The old
// linphone_core_add_to_conference only added the current call, leaving held calls held.
- (void)startConference {
  if (!theLinphoneCore) return;
  SplitProbeFollow(@"MERGE"); // [SPLIT] TEMP
  // Only answered calls: a call still ringing or dialing must not be joined
  // into the conference before anyone picks it up.
  bctbx_list_t *calls = NULL;
  for (const bctbx_list_t *it = linphone_core_get_calls(theLinphoneCore); it != NULL;
       it = it->next) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    LinphoneCallState state = linphone_call_get_state(call);
    if (state == LinphoneCallStateStreamsRunning || state == LinphoneCallStatePaused ||
        state == LinphoneCallStatePausedByRemote) {
      calls = bctbx_list_append(calls, call);
    }
  }
  int callsCount = (int)bctbx_list_size(calls);
  if (callsCount < 2) {
    NSLog(@"[Conference] merge skipped, %d answered call(s)", callsCount);
    bctbx_list_free(calls);
    return;
  }

  LinphoneConferenceParams *params =
      linphone_core_create_conference_params_2(theLinphoneCore, NULL);
  linphone_conference_params_enable_audio(params, TRUE);
  linphone_conference_params_enable_video(params, FALSE);
  linphone_conference_params_enable_chat(params, FALSE);
  linphone_conference_params_set_account(
      params, linphone_core_get_default_account(theLinphoneCore));
  linphone_conference_params_set_subject(params, "Local group call");
  linphone_conference_params_set_security_level(
      params, LinphoneConferenceSecurityLevelPointToPoint);

  LinphoneConference *conference =
      linphone_core_create_conference_with_params(theLinphoneCore, params);
  linphone_conference_params_unref(params);
  if (!conference) {
    NSLog(@"[Conference] merge failed: conference not created");
    bctbx_list_free(calls);
    return;
  }
  LinphoneStatus status = linphone_conference_add_participants(conference, calls);
  bctbx_list_free(calls);
  if (status != 0) NSLog(@"[Conference] merge: add_participants failed status=%d", status);
  // [SPLIT] TEMP BEGIN - with Documents/split-auto saying "on", split right after the merge
  if ([SplitProbeAutoMode() isEqualToString:@"on"]) {
    [self splitConferenceWithCompletion:^(BOOL split) {
      SplitProbeWrite([NSString stringWithFormat:@"AUTO SPLIT completion=%d", split]);
    }];
  }
  // [SPLIT] TEMP END
}

// NO during call state changes or conference setup (held calls there aren't settled yet).
- (BOOL)areCallsSettled {
  if (!theLinphoneCore) return YES;
  int heldByPeer = 0;
  for (const bctbx_list_t *it = linphone_core_get_calls(theLinphoneCore); it != NULL; it = it->next) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    BOOL inConference = linphone_call_get_conference(call) != NULL;
    LinphoneCallState state = linphone_call_get_state(call);
    if ([self isChangingState:state]) return NO;
    switch (state) {
    case LinphoneCallStatePausedByRemote:
      if (inConference && ++heldByPeer > 1) return NO;
      break;
    case LinphoneCallStateStreamsRunning:
    case LinphoneCallStateEnd:
    case LinphoneCallStateError:
    case LinphoneCallStateReleased:
      break;
    default:
      if (inConference) return NO;
      break;
    }
  }
  return YES;
}

- (void)finishPendingSplit:(BOOL)split {
  void (^completion)(BOOL) = _pendingSplit;
  _pendingSplit = nil;
  if (completion) completion(split);
}

- (void)splitConference {
  [self splitConferenceWithCompletion:nil];
}

// Split back into separate calls, like Android (CansCenter.splitConference): remove every participant
// (back to one-to-one calls), then end the conference. linphone_core_leave_conference only removed us.
// Waits until every call is settled: splitting earlier leaves a call marked as inside the ended
// conference, and two calls opening the microphone abort the app. Main thread only.
- (void)splitConferenceWithCompletion:(void (^)(BOOL split))completion {
  SplitProbeFollow(@"SPLIT"); // [SPLIT] TEMP
  SplitProbeWatchMain(); // [SPLIT] TEMP
  LinphoneConference *conference =
      theLinphoneCore ? linphone_core_get_conference(theLinphoneCore) : NULL;
  if (!conference || _pendingSplit) {
    if (completion) completion(NO);
    return;
  }
  // Never nil while waiting: nil means "no split in progress".
  if (!completion) completion = ^(BOOL split) {};
  _pendingSplit = [completion copy];
  NSUInteger token = ++_splitToken;
  // Removing the last participant may destroy the conference; hold it meanwhile.
  linphone_conference_ref(conference);

  __block int settledChecks = 0;
  PollOnMain(kSplitWaitPolls, ^BOOL(BOOL timedOut) {
    BOOL cancelled = self->_splitToken != token || !self->_pendingSplit;
    if (cancelled || ![self isConferenceLive:conference]) {
      if (!cancelled) [self finishPendingSplit:NO];
      linphone_conference_unref(conference);
      return YES;
    }
    // Two in a row: Linphone also queues an update for a call that is already StreamsRunning.
    settledChecks = [self areCallsSettled] ? settledChecks + 1 : 0;
    if (settledChecks >= 2) {
      [self removeParticipantsAndEndConference:conference token:token];
      return YES;
    }
    if (timedOut) {
      NSLog(@"[Conference] split skipped: calls still changing");
      SplitProbeDump(@"SPLIT timed out"); // [SPLIT] TEMP
      [self finishPendingSplit:NO];
      linphone_conference_unref(conference);
    }
    return timedOut;
  });
}

- (BOOL)isConferenceLive:(LinphoneConference *)conference {
  LinphoneConferenceState state = linphone_conference_get_state(conference);
  return state != LinphoneConferenceStateTerminationPending &&
         state != LinphoneConferenceStateTerminated &&
         state != LinphoneConferenceStateDeleted;
}

// Takes over the caller's ref on `conference`.
- (void)removeParticipantsAndEndConference:(LinphoneConference *)conference token:(NSUInteger)token {
  // A call the peer is holding goes last: Linphone skips it unless it's the last one, leaving it
  // marked as inside the ended conference.
  bctbx_list_t *calls = NULL;
  LinphoneCall *heldByPeer = NULL;
  for (const bctbx_list_t *it = linphone_core_get_calls(theLinphoneCore); it != NULL; it = it->next) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    if (linphone_call_get_conference(call) != conference) continue;
    linphone_call_ref(call);
    if (linphone_call_get_state(call) == LinphoneCallStatePausedByRemote) {
      heldByPeer = call;  // areCallsSettled allows only one
    } else {
      calls = bctbx_list_append(calls, call);
    }
  }
  if (heldByPeer) calls = bctbx_list_append(calls, heldByPeer);
  // The return value is no use: Linphone 5.4.116 reports failure for removals that worked.
  // Removing the second-to-last call also takes the last one out; skip it then.
  for (bctbx_list_t *it = calls; it != NULL; it = it->next) {
    LinphoneCall *call = (LinphoneCall *)it->data;
    if (linphone_call_get_conference(call) == conference) {
      linphone_conference_remove_participant_3(conference, call);
    }
  }
  bctbx_list_free_with_data(calls, (bctbx_list_free_func)linphone_call_unref);
  SplitProbeDump(@"SPLIT removed"); // [SPLIT] TEMP

  // Android waits 200 ms before terminating; do it without blocking the main thread.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
    if ([self isConferenceLive:conference]) linphone_conference_terminate(conference);
    linphone_conference_unref(conference);
    if (self->_splitToken == token) [self finishPendingSplit:YES];
  });
}

- (void)dtmfKeypad:(NSString *)numberDtmf key:(NSString *)key {
  LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
  if (call && key.length > 0) {
    linphone_call_send_dtmf(call, [key characterAtIndex:0]);
  }
}

- (void)applySmartPlaybackGain:(BOOL)isExtension {
  linphone_core_set_playback_gain_db(theLinphoneCore,
                                     isExtension ? 0.0f : 6.0f);
}

- (void)setPlaybackGain:(NSString *)gain {
  linphone_core_set_playback_gain_db(theLinphoneCore, [gain floatValue]);
}

- (BOOL)getEchoCancellation {
  return theLinphoneCore ? linphone_core_echo_cancellation_enabled(theLinphoneCore) : NO;
}

- (void)setEchoCancellationEnabled:(BOOL)enabled {
  if (theLinphoneCore) linphone_core_enable_echo_cancellation(theLinphoneCore, enabled);
}

- (BOOL)getAdaptiveRateControl {
  return theLinphoneCore ? linphone_core_adaptive_rate_control_enabled(theLinphoneCore) : NO;
}

- (void)setAdaptiveRateControlEnabled:(BOOL)enabled {
  if (theLinphoneCore) linphone_core_enable_adaptive_rate_control(theLinphoneCore, enabled);
}

- (float)getMicrophoneGainDb {
  return theLinphoneCore ? linphone_core_get_mic_gain_db(theLinphoneCore) : 0.0f;
}

- (void)setMicrophoneGainDb:(float)gain {
  if (theLinphoneCore) linphone_core_set_mic_gain_db(theLinphoneCore, gain);
}

- (float)getPlaybackGainDb {
  return theLinphoneCore ? linphone_core_get_playback_gain_db(theLinphoneCore) : 0.0f;
}

- (int)getCodecBitrateKbps {
  if (!theLinphoneCore) return 0;
  static const int kAllowedBitrates[] = {10, 15, 20, 36, 64, 128};
  static const int kCount = 6;
  const bctbx_list_t *it = linphone_core_get_audio_payload_types(theLinphoneCore);
  for (; it != NULL; it = it->next) {
    LinphonePayloadType *pt = (LinphonePayloadType *)it->data;
    if (!linphone_payload_type_is_vbr(pt)) continue;
    int br = linphone_payload_type_get_normal_bitrate(pt);
    for (int i = 0; i < kCount; i++) {
      if (kAllowedBitrates[i] == br) return br;
    }
  }
  return 0;
}

- (void)setCodecBitrateKbps:(int)kbps {
  if (!theLinphoneCore) return;
  const bctbx_list_t *it = linphone_core_get_audio_payload_types(theLinphoneCore);
  for (; it != NULL; it = it->next) {
    LinphonePayloadType *pt = (LinphonePayloadType *)it->data;
    if (linphone_payload_type_is_vbr(pt)) {
      linphone_payload_type_set_normal_bitrate(pt, kbps);
    }
  }
}

- (NSString *)getCodecsListJSON {
  if (!theLinphoneCore) return @"[]";
  NSMutableArray *list = [NSMutableArray array];
  const bctbx_list_t *it = linphone_core_get_audio_payload_types(theLinphoneCore);
  for (; it != NULL; it = it->next) {
    LinphonePayloadType *pt = (LinphonePayloadType *)it->data;
    const char *mime = linphone_payload_type_get_mime_type(pt);
    int clock = linphone_payload_type_get_clock_rate(pt);
    BOOL enabled = linphone_payload_type_enabled(pt);
    [list addObject:@{
      @"mimeType": mime ? @(mime) : @"",
      @"clockRate": [@(clock) stringValue],
      @"value": @(enabled)
    }];
  }
  NSData *data = [NSJSONSerialization dataWithJSONObject:list options:0 error:nil];
  return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[]";
}

- (void)setPayLoadAtIndex:(int)index enabled:(BOOL)enabled {
  if (!theLinphoneCore) return;
  LinphonePayloadType *pt = (LinphonePayloadType *)bctbx_list_nth_data(
      linphone_core_get_audio_payload_types(theLinphoneCore), index);
  if (pt) linphone_payload_type_enable(pt, enabled);
}

// ── Ringtone / Vibrate ────────────────────────────────────────────────────

- (BOOL)getDeviceRingtone {
  return theLinphoneCore ? linphone_core_get_ring(theLinphoneCore) == NULL : NO;
}

- (void)setDeviceRingtone:(BOOL)useDevice {
  if (!theLinphoneCore) return;
  linphone_core_set_ring(theLinphoneCore, useDevice ? NULL : "");
}

- (BOOL)getVibrateOnIncomingCall {
  return theLinphoneCore ? linphone_core_is_vibration_on_incoming_call_enabled(theLinphoneCore) : NO;
}

- (void)setVibrateOnIncomingCallEnabled:(BOOL)enabled {
  if (theLinphoneCore) linphone_core_enable_vibration_on_incoming_call(theLinphoneCore, enabled);
}

// ── Encryption ────────────────────────────────────────────────────────────

- (NSString *)getMediaEncryptionName {
  if (!theLinphoneCore) return @"None";
  switch (linphone_core_get_media_encryption(theLinphoneCore)) {
    case LinphoneMediaEncryptionSRTP: return @"SRTP";
    case LinphoneMediaEncryptionZRTP: return @"ZRTP";
    case LinphoneMediaEncryptionDTLS: return @"DTLS";
    default: return @"None";
  }
}

- (void)setMediaEncryption:(int)position {
  if (!theLinphoneCore) return;
  LinphoneMediaEncryption enc;
  switch (position) {
    case 1: enc = LinphoneMediaEncryptionSRTP; break;
    case 2: enc = LinphoneMediaEncryptionZRTP; break;
    case 3: enc = LinphoneMediaEncryptionDTLS; break;
    default: enc = LinphoneMediaEncryptionNone; break;
  }
  linphone_core_set_media_encryption(theLinphoneCore, enc);
}

- (BOOL)getEncryptionMandatory {
  return theLinphoneCore ? linphone_core_is_media_encryption_mandatory(theLinphoneCore) : NO;
}

- (void)setEncryptionMandatory:(BOOL)mandatory {
  if (theLinphoneCore) linphone_core_set_media_encryption_mandatory(theLinphoneCore, mandatory);
}

// ── DTMF ──────────────────────────────────────────────────────────────────

- (BOOL)getSipInfoDtmf {
  return theLinphoneCore ? linphone_core_get_use_info_for_dtmf(theLinphoneCore) : NO;
}

- (void)setSipInfoDtmf:(BOOL)enabled {
  if (theLinphoneCore) linphone_core_set_use_info_for_dtmf(theLinphoneCore, enabled);
}

- (BOOL)getUseRfc2833ForDtmf {
  return theLinphoneCore ? linphone_core_get_use_rfc2833_for_dtmf(theLinphoneCore) : YES;
}

- (void)setUseRfc2833ForDtmf:(BOOL)enabled {
  if (theLinphoneCore) linphone_core_set_use_rfc2833_for_dtmf(theLinphoneCore, enabled);
}

// ── Call Behaviour ────────────────────────────────────────────────────────

- (int)getIncomingTimeout {
  return theLinphoneCore ? linphone_core_get_inc_timeout(theLinphoneCore) : 30;
}

- (void)setIncomingTimeout:(int)seconds {
  if (theLinphoneCore) linphone_core_set_inc_timeout(theLinphoneCore, seconds);
}

// ── Network ───────────────────────────────────────────────────────────────

- (BOOL)getWifiOnly {
  return theLinphoneCore ? linphone_core_wifi_only_enabled(theLinphoneCore) : NO;
}

- (void)setWifiOnly:(BOOL)enabled {
  if (theLinphoneCore) linphone_core_enable_wifi_only(theLinphoneCore, enabled);
}

- (BOOL)getAllowIpv6 {
  return theLinphoneCore ? linphone_core_ipv6_enabled(theLinphoneCore) : NO;
}

- (void)setAllowIpv6:(BOOL)enabled {
  if (theLinphoneCore) linphone_core_enable_ipv6(theLinphoneCore, enabled);
}

- (BOOL)getRandomPorts {
  if (!theLinphoneCore) return NO;
  const LinphoneTransports *t = linphone_core_get_transports(theLinphoneCore);
  int udp = linphone_transports_get_udp_port(t);
  int tcp = linphone_transports_get_tcp_port(t);
  return udp == -1 || (udp == 0 && tcp == -1);
}

- (void)setRandomPorts:(BOOL)random {
  if (!theLinphoneCore) return;
  int port = random ? -1 : 5060;
  LinphoneTransports *t = linphone_factory_create_transports(linphone_factory_get());
  linphone_transports_set_udp_port(t, port);
  linphone_transports_set_tcp_port(t, port);
  linphone_transports_set_tls_port(t, -1);
  linphone_core_set_transports(theLinphoneCore, t);
  linphone_transports_unref(t);
}

- (int)getJitterBuffer {
  return theLinphoneCore ? linphone_core_get_audio_jittcomp(theLinphoneCore) : 0;
}

- (void)setJitterBuffer:(int)ms {
  if (!theLinphoneCore) return;
  linphone_core_set_audio_jittcomp(theLinphoneCore, ms);
  linphone_core_enable_audio_adaptive_jittcomp(theLinphoneCore, ms == 999);
}

// ── Logging ───────────────────────────────────────────────────────────────

- (NSString *)getLogsUploadServerURL {
  if (!theLinphoneCore) return @"";
  const char *url = linphone_core_get_log_collection_upload_server_url(theLinphoneCore);
  return url ? @(url) : @"";
}

- (void)setLogsUploadServerURL:(NSString *)url {
  if (theLinphoneCore) {
    linphone_core_set_log_collection_upload_server_url(theLinphoneCore, [url UTF8String]);
  }
}

- (void)uploadLogCollection {
  if (theLinphoneCore) linphone_core_upload_log_collection(theLinphoneCore);
}

- (void)resetLogCollection {
  linphone_core_reset_log_collection();
}

// ── Echo Calibration / Tester ─────────────────────────────────────────────

- (void)startEchoCancellerCalibration {
  if (theLinphoneCore) linphone_core_start_echo_canceller_calibration(theLinphoneCore);
}

- (void)toggleEchoTester {
  if (!theLinphoneCore) return;
  if (_echoTesterRunning) {
    linphone_core_stop_echo_tester(theLinphoneCore);
    _echoTesterRunning = NO;
  } else {
    linphone_core_start_echo_tester(theLinphoneCore, 0);
    _echoTesterRunning = YES;
  }
}

// ==========================================
// MARK: - Audio Hardware
// ==========================================

- (BOOL)isSpeakerEnabled {
  if (theLinphoneCore) {
    LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
    const LinphoneAudioDevice *dev = call
        ? linphone_call_get_output_audio_device(call)
        : linphone_core_get_output_audio_device(theLinphoneCore);
    if (dev) {
      LinphoneAudioDeviceType t = linphone_audio_device_get_type(dev);
      BOOL isSpeaker = (t == LinphoneAudioDeviceTypeSpeaker);
      NSLog(@"[LinphoneManager] isSpeakerEnabled: Linphone device type=%d isSpeaker=%d", (int)t, (int)isSpeaker);
      return isSpeaker;
    }
    NSLog(@"[LinphoneManager] isSpeakerEnabled: Linphone device=NULL, falling back to AVAudioSession");
  }
  // Fallback: Linphone core not ready or no call — read AVAudioSession.
  AVAudioSessionRouteDescription *route =
      [[AVAudioSession sharedInstance] currentRoute];
  for (AVAudioSessionPortDescription *desc in [route outputs]) {
    if ([[desc portType] isEqualToString:AVAudioSessionPortBuiltInSpeaker]) {
      NSLog(@"[LinphoneManager] isSpeakerEnabled: AVAudioSession=Speaker → YES");
      return YES;
    }
  }
  NSLog(@"[LinphoneManager] isSpeakerEnabled: AVAudioSession=Receiver → NO");
  return NO;
}

- (void)toggleSpeaker {
  BOOL currentlyOn = [self isSpeakerEnabled];
  NSLog(@"[LinphoneManager] toggleSpeaker: currentlyOn=%d → routing to %@", currentlyOn, currentlyOn ? @"earpiece" : @"speaker");
  if (currentlyOn) {
    [self routeAudioToEarpiece];
  } else {
    [self routeAudioToSpeaker];
  }
  [[NSNotificationCenter defaultCenter] postNotificationName:@"dataFromAudio"
                                                      object:nil];
}

- (BOOL)isMicMuted {
  return !linphone_core_mic_enabled(theLinphoneCore);
}

- (BOOL)toggleMute {
  BOOL currentMute = !linphone_core_mic_enabled(theLinphoneCore);
  linphone_core_enable_mic(theLinphoneCore, currentMute);
  return !linphone_core_mic_enabled(theLinphoneCore);
}

- (BOOL)isBluetoothAudioRouteAvailable {
  if (!theLinphoneCore) return NO;
  const bctbx_list_t *devices = linphone_core_get_audio_devices(theLinphoneCore);
  for (const bctbx_list_t *it = devices; it != NULL; it = it->next) {
    LinphoneAudioDevice *dev = (LinphoneAudioDevice *)it->data;
    if (linphone_audio_device_get_type(dev) == LinphoneAudioDeviceTypeBluetooth) {
      return YES;
    }
  }
  return NO;
}

- (BOOL)isBluetoothState {
  if (!theLinphoneCore) return NO;
  LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
  if (!call) return NO;
  const LinphoneAudioDevice *dev = linphone_call_get_output_audio_device(call);
  if (dev && linphone_audio_device_get_type(dev) == LinphoneAudioDeviceTypeBluetooth) {
    return YES;
  }
  return NO;
}

- (BOOL)isBluetoothDevices {
  if (!theLinphoneCore) return NO;
  const bctbx_list_t *devices = linphone_core_get_extended_audio_devices(theLinphoneCore);
  for (const bctbx_list_t *it = devices; it != NULL; it = it->next) {
    LinphoneAudioDevice *dev = (LinphoneAudioDevice *)it->data;
    if (linphone_audio_device_get_type(dev) == LinphoneAudioDeviceTypeBluetooth) {
      return YES;
    }
  }
  return NO;
}

- (void)routeAudioToSpeaker {
  if (!theLinphoneCore) return;
  LinphoneAudioDevice *speaker = NULL;
  const bctbx_list_t *devices = linphone_core_get_audio_devices(theLinphoneCore);
  NSMutableArray *names = [NSMutableArray array];
  for (const bctbx_list_t *it = devices; it != NULL; it = it->next) {
    LinphoneAudioDevice *dev = (LinphoneAudioDevice *)it->data;
    LinphoneAudioDeviceType t = linphone_audio_device_get_type(dev);
    const char *n = linphone_audio_device_get_device_name(dev);
    [names addObject:[NSString stringWithFormat:@"%s(t=%d)", n ?: "?", (int)t]];
    if (t == LinphoneAudioDeviceTypeSpeaker) {
      speaker = dev;
    }
  }
  NSLog(@"[LinphoneManager] routeAudioToSpeaker: devices=%@ found=%d", names, speaker != NULL);
  if (speaker) {
    LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
    if (call) {
      linphone_call_set_output_audio_device(call, speaker);
    } else {
      linphone_core_set_output_audio_device(theLinphoneCore, speaker);
    }
  }
  // `.voiceChat` mode defaults to earpiece; Linphone's outputAudioDevice alone
  // doesn't change the OS route. Always apply the AVAudioSession override.
  NSError *err = nil;
  [[AVAudioSession sharedInstance]
      overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker
                        error:&err];
  if (err) {
    NSLog(@"[LinphoneManager] routeAudioToSpeaker: overrideOutputAudioPort err=%@", err);
  }
}

- (void)routeAudioToEarpiece {
  if (!theLinphoneCore) return;
  LinphoneAudioDevice *earpiece = NULL;
  LinphoneAudioDevice *defaultDev = NULL;
  const bctbx_list_t *devices = linphone_core_get_audio_devices(theLinphoneCore);
  NSMutableArray *names = [NSMutableArray array];
  for (const bctbx_list_t *it = devices; it != NULL; it = it->next) {
    LinphoneAudioDevice *dev = (LinphoneAudioDevice *)it->data;
    LinphoneAudioDeviceType t = linphone_audio_device_get_type(dev);
    const char *n = linphone_audio_device_get_device_name(dev);
    [names addObject:[NSString stringWithFormat:@"%s(t=%d)", n ?: "?", (int)t]];
    if (t == LinphoneAudioDeviceTypeEarpiece) {
      earpiece = dev;
    } else if (t == LinphoneAudioDeviceTypeMicrophone && !defaultDev) {
      // On iPhone, the [default] card (Microphone type) routes to earpiece/receiver
      // when not in speaker mode — explicit Earpiece device is often absent.
      defaultDev = dev;
    }
  }
  LinphoneAudioDevice *target = earpiece ?: defaultDev;
  NSLog(@"[LinphoneManager] routeAudioToEarpiece: devices=%@ earpiece=%d default=%d target=%p", names, earpiece != NULL, defaultDev != NULL, target);
  if (target) {
    LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
    if (call) {
      linphone_call_set_output_audio_device(call, target);
    } else {
      linphone_core_set_output_audio_device(theLinphoneCore, target);
    }
    NSLog(@"[LinphoneManager] routeAudioToEarpiece: done");
  } else {
    NSLog(@"[LinphoneManager] routeAudioToEarpiece: NO EARPIECE OR DEFAULT DEVICE FOUND");
  }
}

- (void)routeAudioToBluetooth {
  if (!theLinphoneCore) return;
  LinphoneAudioDevice *bluetooth = NULL;
  const bctbx_list_t *devices = linphone_core_get_audio_devices(theLinphoneCore);
  for (const bctbx_list_t *it = devices; it != NULL; it = it->next) {
    LinphoneAudioDevice *dev = (LinphoneAudioDevice *)it->data;
    if (linphone_audio_device_get_type(dev) == LinphoneAudioDeviceTypeBluetooth) {
      bluetooth = dev;
      break;
    }
  }
  if (bluetooth) {
    LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
    if (call) {
      linphone_call_set_output_audio_device(call, bluetooth);
    } else {
      linphone_core_set_output_audio_device(theLinphoneCore, bluetooth);
    }
  }
}

- (void)pauseCall {
  if (!theLinphoneCore) return;
  LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
  if (call) linphone_call_pause(call);
}

- (NSString *)destinationUsername {
  if (!theLinphoneCore) return @"";
  LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
  if (!call) return @"";
  const LinphoneAddress *addr = linphone_call_get_remote_address(call);
  if (!addr) return @"";
  const char *username = linphone_address_get_username(addr);
  return username ? [NSString stringWithUTF8String:username] : @"";
}

- (int)missedCallsCount {
  if (!theLinphoneCore) return 0;
  return linphone_core_get_missed_calls_count(theLinphoneCore);
}

- (BOOL)transferCallNow:(NSString *)phoneNumber {
    if (!theLinphoneCore) return NO;
    LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
    if (!call) {
        const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
        if (calls) call = (LinphoneCall *)calls->data;
    }
    if (!call) {
        NSLog(@"[LinphoneManager] transferCallNow: no active call");
        return NO;
    }
    LinphoneAddress *address = linphone_core_interpret_url(theLinphoneCore, [phoneNumber UTF8String]);
    if (!address) {
        NSLog(@"[LinphoneManager] transferCallNow: could not resolve address for %@", phoneNumber);
        return NO;
    }
    NSLog(@"[LinphoneManager] transferCallNow: blind transfer to %@", phoneNumber);
    linphone_call_transfer_to(call, address);
    linphone_address_unref(address);
    return YES;
}

- (BOOL)transferCallAskFirst:(NSString *)phoneNumber {
    if (!theLinphoneCore) return NO;
    int callCount = linphone_core_get_calls_nb(theLinphoneCore);
    if (callCount != 2) {
        NSLog(@"[LinphoneManager] transferCallAskFirst: need exactly 2 calls, got %d", callCount);
        return NO;
    }
    const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
    LinphoneCall *call1 = (LinphoneCall *)calls->data;
    LinphoneCall *call2 = (LinphoneCall *)calls->next->data;

    // Identify which call is paused (original caller to transfer) and which is active
    // (transfer target). linphone_call_transfer_to_another(pausedCall, activeCall)
    // transfers the paused call to the active call's endpoint.
    LinphoneCall *pausedCall = NULL;
    LinphoneCall *activeCall = NULL;
    LinphoneCallState state1 = linphone_call_get_state(call1);
    LinphoneCallState state2 = linphone_call_get_state(call2);

    if (state1 == LinphoneCallPaused || state1 == LinphoneCallPausedByRemote) {
        pausedCall = call1;
        activeCall = call2;
    } else if (state2 == LinphoneCallPaused || state2 == LinphoneCallPausedByRemote) {
        pausedCall = call2;
        activeCall = call1;
    } else {
        // Fallback: treat the current call as active, the other as the one to transfer.
        LinphoneCall *current = linphone_core_get_current_call(theLinphoneCore);
        activeCall = current ? current : call1;
        pausedCall = (activeCall == call1) ? call2 : call1;
    }

    NSLog(@"[LinphoneManager] transferCallAskFirst: attended transfer (pausedCall→activeCall)");
    linphone_call_transfer_to_another(pausedCall, activeCall);
    return YES;
}

// ==========================================
// MARK: - Call Event Bridge
// ==========================================

static void linphone_iphone_call_state(LinphoneCore *lc, LinphoneCall *call,
                                        LinphoneCallState state,
                                        const char *message) {
  LinphoneManager *manager = [LinphoneManager sharedInstance];
  SplitProbeDump([NSString stringWithFormat:@"state->%s", linphone_call_state_to_string(state)]); // [SPLIT] TEMP
  NSString *stateStr = [manager convertCallStateToString:state];
  NSString *msgStr = message ? [NSString stringWithUTF8String:message] : @"";

  // Default-account gate: decline INVITEs not addressed to the current default account.
  // Guards against ghost calls (stale proxy routing post-sign-out) and wrong-account routing.
  // Rejecting before kLinphoneCallStateUpdate prevents the IncomingCallScreen from appearing.
  if (state == LinphoneCallIncomingReceived || state == LinphoneCallIncomingEarlyMedia) {
    const LinphoneCallLog *callLog = linphone_call_get_call_log(call);
    const LinphoneAddress *toAddr = callLog ? linphone_call_log_get_to_address(callLog) : NULL;
    const char *toUser = toAddr ? linphone_address_get_username(toAddr) : NULL;
    const char *toDomain = toAddr ? linphone_address_get_domain(toAddr) : NULL;
    LinphoneAccount *defaultAcct = linphone_core_get_default_account(lc);
    const LinphoneAccountParams *ap = defaultAcct ? linphone_account_get_params(defaultAcct) : NULL;
    const LinphoneAddress *identity = ap ? linphone_account_params_get_identity_address(ap) : NULL;
    const char *localUser = identity ? linphone_address_get_username(identity) : NULL;
    const char *localDomain = identity ? linphone_address_get_domain(identity) : NULL;
    if (!localUser) {
      // No default account identity (startup race or post sign-out) — cannot
      // validate ownership so decline to prevent ghost calls slipping through.
      NSLog(@"[LinphoneManager] Declining call: no default account identity available");
      linphone_call_decline(call, LinphoneReasonDeclined);
      return;
    }
    if (toUser) {
      // Match on username AND domain when both sides have a domain — prevents
      // false-accept if the same username exists on a different SIP domain.
      // Fall back to username-only when either side's domain is missing.
      BOOL userMatch = strcmp(toUser, localUser) == 0;
      BOOL domainMatch = (!toDomain || !localDomain || strcmp(toDomain, localDomain) == 0);
      if (!userMatch || !domainMatch) {
        NSLog(@"[LinphoneManager] Declining call: INVITE targets '%s@%s' but default account is '%s@%s'",
              toUser, toDomain ?: "?", localUser, localDomain ?: "?");
        linphone_call_decline(call, LinphoneReasonDeclined);
        return;
      }
    }
  }

  // Busy-decline: reject second INVITE before posting kLinphoneCallStateUpdate.
  // Without this, JS shows IncomingCallScreen and CallKit shows a second native call UI.
  // Capture remote address before decline() — it's nil after End state.
  if (state == LinphoneCallIncomingReceived || state == LinphoneCallIncomingEarlyMedia) {
    BOOL hasActiveCall = NO;
    const bctbx_list_t *calls = linphone_core_get_calls(lc);
    while (calls) {
      LinphoneCall *c = (LinphoneCall *)calls->data;
      if (c != call) {
        LinphoneCallState cs = linphone_call_get_state(c);
        if (cs == LinphoneCallStreamsRunning || cs == LinphoneCallConnected ||
            cs == LinphoneCallPaused       || cs == LinphoneCallPausedByRemote ||
            cs == LinphoneCallUpdating     || cs == LinphoneCallUpdatedByRemote) {
          hasActiveCall = YES;
          break;
        }
      }
      calls = calls->next;
    }
    if (hasActiveCall) {
      const LinphoneAddress *addr = linphone_call_get_remote_address(call);
      const char *fromUser = addr ? linphone_address_get_username(addr) : NULL;
      NSString *callerPhone = fromUser ? [NSString stringWithUTF8String:fromUser] : @"";
      NSLog(@"[LinphoneManager] Busy-decline: active call exists, declining %@ with LinphoneReasonBusy", callerPhone);
      // Emit busy-decline only for IncomingEarlyMedia (Swift handles IncomingReceived) so JS can log a missed call.
      if (state == LinphoneCallIncomingEarlyMedia && callerPhone.length > 0) {
        const LinphoneCallParams *remoteParams = linphone_call_get_remote_params(call);
        BOOL hasVideo = remoteParams &&
          linphone_call_params_video_enabled(remoteParams) &&
          (linphone_call_params_get_video_direction(remoteParams) != LinphoneMediaDirectionInactive);
        [[NSNotificationCenter defaultCenter] postNotificationName:@"CansBusyDeclinedCall"
                                                            object:nil
                                                          userInfo:@{
          @"phoneNumber": callerPhone,
          @"isVideo": @(hasVideo),
          @"timestamp": @([[NSDate date] timeIntervalSince1970] * 1000.0)
        }];
      }
      // Decline at C level to send SIP 486. Swift CallManager owns the CansBusyDeclinedCall
      // notification for IncomingReceived — suppress kLinphoneCallStateUpdate so JS never sees IncomingCall.
      linphone_call_decline(call, LinphoneReasonBusy);
      return;
    }
  }

  // Voicemail detection via SIP headers.
  if (state == LinphoneCallOutgoingEarlyMedia || state == LinphoneCallOutgoingProgress ||
      state == LinphoneCallConnected || state == LinphoneCallStreamsRunning) {

      const LinphoneCallParams *params = linphone_call_get_params(call);
      if (linphone_call_get_dir(call) == LinphoneCallOutgoing &&
          linphone_call_params_video_enabled(params)) {

          const LinphoneCallParams *remoteParams = linphone_call_get_remote_params(call);
          if (remoteParams) {
              const char *diversion = linphone_call_params_get_custom_header(remoteParams, "Diversion");
              const char *contact = linphone_call_params_get_custom_header(remoteParams, "Contact");
              const char *xVoicemail = linphone_call_params_get_custom_header(remoteParams, "X-Voicemail");

              BOOL isVoicemail = NO;
              if (diversion && (strcasestr(diversion, "voicemail") || strcasestr(diversion, "vmail"))) isVoicemail = YES;
              if (contact && (strcasestr(contact, "voicemail") || strcasestr(contact, "vmail"))) isVoicemail = YES;
              if (xVoicemail && strcasecmp(xVoicemail, "yes") == 0) isVoicemail = YES;

              if (isVoicemail) {
                  NSLog(@"[LinphoneManager] Voicemail detected via SIP headers. Terminating call.");
                  linphone_call_terminate(call);

                  // Emit as MissCall to match Android behavior
                  NSDictionary *dict = @{@"stateString": @"MissCall", @"message": @"Voicemail detected"};
                  [[NSNotificationCenter defaultCenter] postNotificationName:kLinphoneCallStateUpdate object:nil userInfo:dict];
                  return;
              }
          }
      }
  }

  // Suppress CallEnd/Error/Released for secondary calls while another call is live —
  // prevents JS from treating them as the active call ending.
  BOOL isTerminalStateForPhantom = (state == LinphoneCallEnd ||
                                    state == LinphoneCallError ||
                                    state == LinphoneCallReleased);
  if (isTerminalStateForPhantom) {
    BOOL hasOtherLiveCall = NO;
    const bctbx_list_t *allCalls = linphone_core_get_calls(lc);
    while (allCalls) {
      LinphoneCall *other = (LinphoneCall *)allCalls->data;
      if (other != call) {
        LinphoneCallState os = linphone_call_get_state(other);
        if (os == LinphoneCallStreamsRunning || os == LinphoneCallConnected ||
            os == LinphoneCallPaused         || os == LinphoneCallPausedByRemote ||
            os == LinphoneCallUpdating       || os == LinphoneCallUpdatedByRemote) {
          hasOtherLiveCall = YES;
          break;
        }
      }
      allCalls = allCalls->next;
    }
    // An outgoing call added from the app (Add call) that fails or ends still has its own
    // CallingScreen on top. JS pops that screen on CallEnd/Error, so suppressing it left the
    // screen stuck on "Calling" with the first call on hold (2026-11-17). Android emits it.
    // Released stays suppressed; incoming secondary calls (call waiting) keep the old rule.
    BOOL isAddedOutgoingEnd = (state != LinphoneCallReleased &&
                               linphone_call_get_dir(call) == LinphoneCallOutgoing);
    if (hasOtherLiveCall && !isAddedOutgoingEnd) {
      return;
    }
  }

  NSLog(@"[LinphoneManager][VideoCall] call_state_changed: state=%@ message=%s", stateStr, message ?: "");

  // Remote Video State Monitoring — mirrors Android's lastRemoteCameraOnState.
  // Skip during LinphoneCallUpdating: remote params reflect mid-negotiation SDP which
  if (state == LinphoneCallStreamsRunning || state == LinphoneCallUpdatedByRemote) {
      const LinphoneCallParams *remoteParams = linphone_call_get_remote_params(call);
      if (remoteParams) {
          BOOL isRemoteVideoEnabled = linphone_call_params_video_enabled(remoteParams);
          LinphoneMediaDirection dir = linphone_call_params_get_video_direction(remoteParams);
          BOOL isSendingVideo = isRemoteVideoEnabled &&
              (dir == LinphoneMediaDirectionSendOnly || dir == LinphoneMediaDirectionSendRecv);
          int newState = isSendingVideo ? 1 : 0;

          // Only fire when value changed — prevents toggling display:none on the remote view
          // during re-INVITEs where the remote camera state is actually unchanged.
          if (newState != manager->_lastRemoteCameraOnState) {
              NSLog(@"[LinphoneManager] onRemoteVideoStateChanged: %d (was %d, state=%d)",
                    isSendingVideo, manager->_lastRemoteCameraOnState, state);
              manager->_lastRemoteCameraOnState = newState;
              [[NSNotificationCenter defaultCenter] postNotificationName:kLinphoneRemoteVideoStateUpdate
                                                                  object:nil
                                                                userInfo:@{@"enabled": @(isSendingVideo)}];
          }
      }
  }

  // Reset remote camera tracking on call tear-down (End, Error, Released).
  // Matches Android: lastRemoteCameraOnState = null on End + Released + Error.
  if (state == LinphoneCallEnd || state == LinphoneCallError || state == LinphoneCallReleased) {
      manager->_lastRemoteCameraOnState = -1;
  }

  // PausedByRemote watchdog: nortp_timeout only fires when the call is in StreamsRunning.
  // If the remote loses internet after sending a hold re-INVITE, the call enters
  // PausedByRemote and nortp_timeout never fires — we stay frozen until session_expires
  // (200s). Schedule a 45s timer to terminate if the call does not resume.
  if (state == LinphoneCallPausedByRemote) {
      [manager schedulePausedByRemoteWatchdog:call];
  } else if (state == LinphoneCallStreamsRunning || state == LinphoneCallConnected ||
             state == LinphoneCallEnd || state == LinphoneCallError ||
             state == LinphoneCallReleased) {
      [manager cancelPausedByRemoteWatchdog];
  }

  // Video-dead ghost watchdog: nortp_timeout can be defeated by the SIP proxy forwarding
  // RTCP RRs after RTP dies. Poll video download bandwidth every 5s and terminate the call
  // after 20s of dead video, but only when the remote SDP still advertises video sending
  // (so intentional audio-only re-INVITEs don't trigger a false positive).
  if (state == LinphoneCallStreamsRunning) {
      const LinphoneCallParams *remoteParamsForGhost = linphone_call_get_remote_params(call);
      BOOL remoteSendsVideo = NO;
      if (remoteParamsForGhost && linphone_call_params_video_enabled(remoteParamsForGhost)) {
          LinphoneMediaDirection dir = linphone_call_params_get_video_direction(remoteParamsForGhost);
          remoteSendsVideo = (dir == LinphoneMediaDirectionSendOnly ||
                              dir == LinphoneMediaDirectionSendRecv);
      }
      if (remoteSendsVideo) {
          [manager scheduleVideoDeadWatchdog:call];
      } else {
          // Remote flipped to audio-only mid-call — stand down the ghost watchdog.
          [manager cancelVideoDeadWatchdog];
      }
  } else if (state == LinphoneCallPaused || state == LinphoneCallPausing ||
             state == LinphoneCallPausedByRemote || state == LinphoneCallEnd ||
             state == LinphoneCallError || state == LinphoneCallReleased) {
      [manager cancelVideoDeadWatchdog];
  }

  // Re-enable mic if the last call ended while muted — mirrors Android onLastCallEnded.
  if (state == LinphoneCallReleased && linphone_core_get_calls_nb(lc) == 0) {
      if (!linphone_core_mic_enabled(lc)) {
          NSLog(@"[LinphoneManager] Mic was muted, re-enabling for next call");
          linphone_core_enable_mic(lc, TRUE);
      }
  }

  // Bluetooth Auto-Routing on StreamsRunning/Connected.
  if (state == LinphoneCallStreamsRunning || state == LinphoneCallConnected) {
      if ([manager isBluetoothAudioRouteAvailable]) {
          [manager routeAudioToBluetooth];
      }
  }

  // Activate Linphone's audio pipeline at StreamsRunning — this is the earliest point
  // where RTP streams actually exist. With use_callkit=1, activateAudioSession is a no-op
  // when called before streams are created (e.g. in acceptCall before acceptWithParams).
  // Calling it here is safe for all three paths:
  //   • Foreground: didActivate never fires → this is the only activation → audio starts ✓
  //   • Background CK (didActivate before StreamsRunning): redundant, idempotent ✓
  //   • Background CK (didActivate after StreamsRunning): preemptive; didActivate is also fine ✓
  if (state == LinphoneCallStreamsRunning) {
      CansBase *cansBase = [CansBase new];
      [cansBase activateLinphoneAudioSession];
  }

  NSDictionary *dict = @{@"stateString" : stateStr, @"message" : msgStr};

  [[NSNotificationCenter defaultCenter]
      postNotificationName:kLinphoneCallStateUpdate
                    object:nil
                  userInfo:dict];
}

static void linphone_iphone_audio_device_changed(LinphoneCore *lc, LinphoneAudioDevice *device) {
    [[NSNotificationCenter defaultCenter] postNotificationName:kLinphoneAudioDeviceUpdate object:nil userInfo:@{@"action": @"onAudioDeviceChanged"}];
}

static void linphone_iphone_audio_devices_list_updated(LinphoneCore *lc) {
    [[NSNotificationCenter defaultCenter] postNotificationName:kLinphoneAudioDeviceUpdate object:nil userInfo:@{@"action": @"onAudioDevicesListUpdated"}];
}

- (NSString *)md5Hash:(NSString *)input {
  const char *cStr = [input UTF8String];
  unsigned char digest[CC_MD5_DIGEST_LENGTH];
  CC_MD5(cStr, (CC_LONG)strlen(cStr), digest);
  NSMutableString *output =
      [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
  for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
    [output appendFormat:@"%02x", digest[i]];
  }
  return output;
}

// convert NSDictionary to JSON String
- (NSString *)jsonStringFromDictionary:(NSDictionary *)dict {
  NSError *error;
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict
                                                     options:0
                                                       error:&error];
  if (!jsonData)
    return @"{}";
  return [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
}

// send Event back to NativeModuleiOS
- (void)postCansEventWithState:(NSString *)state
             payloadDictionary:(NSDictionary *)dict {
  NSString *jsonString = [self jsonStringFromDictionary:dict];
  dispatch_async(dispatch_get_main_queue(), ^{
    // kLinphoneRegistrationUpdate with "stateStr" key — NativeModuleiOS forwards this
    // on the "register" event channel that SignInCANSAccoutScreen listens to.
    [[NSNotificationCenter defaultCenter]
        postNotificationName:kLinphoneRegistrationUpdate
                      object:nil
                    userInfo:@{@"stateStr" : state, @"payload" : jsonString}];
    // kCansCustomRegistrationEvent — keeps "registerAccountSetting" listeners working.
    [[NSNotificationCenter defaultCenter]
        postNotificationName:kCansCustomRegistrationEvent
                      object:nil
                    userInfo:@{@"state" : state, @"message" : jsonString}];
  });
}

- (void)registerCansAccountWithUsername:(NSString *)username
                               password:(NSString *)password
                                 domain:(NSString *)domain
                                 apiURL:(NSString *)apiURL {
  username = [username stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  password = [password stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  domain = [domain stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  apiURL = [apiURL stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

  if (!username.length || !password.length || !domain.length) {
    NSLog(@"[CansConnect] registerCansAccountWithUsername: empty inputs");
    [self postCansEventWithState:@"FAIL" payloadDictionary:@{}];
    return;
  }

  if (apiURL.length > 0 && ![apiURL hasSuffix:@"/"]) {
    apiURL = [apiURL stringByAppendingString:@"/"];
  }

  // The API URL is stored only once this server accepts the sign-in (below): a failed sign-in to
  // another server must not move the session check or password-set of a working account.

  NSString *md5Password = [self md5Hash:password];
  // Build fullUsername without stringWithFormat to avoid any weirdness
  NSString *fullUsername = [username stringByAppendingString:@"@"];
  fullUsername = [fullUsername stringByAppendingString:domain];

  NSString *loginUrlString = [NSString stringWithFormat:@"%@api/v3/sign-in/cc", apiURL];
  NSURL *loginUrl = [NSURL URLWithString:loginUrlString];
  NSMutableURLRequest *loginRequest = [NSMutableURLRequest requestWithURL:loginUrl];
  loginRequest.HTTPMethod = @"POST";
  [loginRequest setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  [loginRequest setValue:@"application/json, text/plain, */*" forHTTPHeaderField:@"Accept"];
  [loginRequest setValue:@"en-US,en;q=0.9,th-TH;q=0.8,th;q=0.7" forHTTPHeaderField:@"Accept-Language"];
  [loginRequest setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
  [loginRequest setValue:@"okhttp/4.9.1" forHTTPHeaderField:@"User-Agent"];

  NSDictionary *loginBody = @{@"username" : fullUsername, @"password" : md5Password};
  NSError *jsonError;
  NSData *jsonData = [NSJSONSerialization dataWithJSONObject:loginBody options:0 error:&jsonError];
  loginRequest.HTTPBody = jsonData;

#if DEBUG
  // Debug builds only: the user@domain identifies the account, so release builds keep it out of the system log.
  NSLog(@"[CansConnect] V3 Login Request: URL=%@ username=%@", loginUrlString, fullUsername);
#endif

  NSURLSession *session = [NSURLSession sharedSession];
  [[session dataTaskWithRequest:loginRequest
      completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data) {
          NSLog(@"[CansConnect] Login V3 network error: %@", error);
          [self postCansEventWithState:@"FAIL" payloadDictionary:@{}];
          return;
        }

        NSHTTPURLResponse *httpResp = (NSHTTPURLResponse *)response;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSDictionary *responseData = json[@"data"];

        if (httpResp.statusCode != 200 || !responseData || [responseData isKindOfClass:[NSNull class]]) {
          NSLog(@"[CansConnect] Login V3 failed: code=%ld message=%@", (long)httpResp.statusCode, json[@"message"]);
          [self postCansEventWithState:@"FAIL" payloadDictionary:@{}];
          return;
        }

        // This server accepted the sign-in. forceSetPasswordWithDomainId: (the reset-required
        // flow below) reads the global key, so it is written before that return.
        [[NSUserDefaults standardUserDefaults] setObject:apiURL forKey:kCANSApiLoginURL];

        NSDictionary *user = responseData[@"user"];
        BOOL passwordResetRequired = [user[@"password_reset_required"] boolValue];
        NSString *token = responseData[@"token"];
        NSString *domainId = user[@"domain_id"];

        if (passwordResetRequired) {
          NSDictionary *payload = @{
            @"action" : @"PASSWORD_RESET_REQUIRED",
            @"token" : token ?: @"",
            @"userId" : user[@"user_id"] ?: @"",
            @"domainId" : domainId ?: @""
          };
          [self postCansEventWithState:@"PASSWORD_RESET_REQUIRED" payloadDictionary:payload];
          return;
        }

        NSString *sipCredsUrlString = [NSString stringWithFormat:@"%@api/v3/%@/sip-credentials", apiURL, domainId];
        NSURL *sipCredsUrl = [NSURL URLWithString:sipCredsUrlString];
        NSMutableURLRequest *sipRequest = [NSMutableURLRequest requestWithURL:sipCredsUrl];
        sipRequest.HTTPMethod = @"GET";
        [sipRequest setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        [sipRequest setValue:@"application/json, text/plain, */*" forHTTPHeaderField:@"Accept"];
        [sipRequest setValue:@"en-US,en;q=0.9,th-TH;q=0.8,th;q=0.7" forHTTPHeaderField:@"Accept-Language"];
        [sipRequest setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];

        [[session dataTaskWithRequest:sipRequest
            completionHandler:^(NSData *sipData, NSURLResponse *sipResponse, NSError *sipError) {
              if (sipError || !sipData) {
                NSLog(@"[CansConnect] SIP credentials network error: %@", sipError);
                [self postCansEventWithState:@"FAIL" payloadDictionary:@{}];
                return;
              }

              NSHTTPURLResponse *sipHttpResp = (NSHTTPURLResponse *)sipResponse;
              NSInteger sipCode = sipHttpResp.statusCode;

              // 404 or 424 = SIP account not yet linked to this user
              if (sipCode == 404 || sipCode == 424) {
                NSDictionary *payload = @{@"action" : @"SIP_NOT_LINKED", @"message" : @"SIP Account not linked"};
                [self postCansEventWithState:@"SIP_NOT_LINKED" payloadDictionary:payload];
                return;
              }

              if (sipCode < 200 || sipCode >= 300) {
                NSLog(@"[CansConnect] SIP credentials failed: code=%ld", (long)sipCode);
                [self postCansEventWithState:@"FAIL" payloadDictionary:@{}];
                return;
              }

              NSDictionary *sipJson = [NSJSONSerialization JSONObjectWithData:sipData options:0 error:nil];
              NSDictionary *credsData = sipJson[@"data"];

              if (!credsData || [credsData isKindOfClass:[NSNull class]]) {
                NSDictionary *payload = @{@"action" : @"SIP_NOT_LINKED", @"message" : @"SIP Account not linked"};
                [self postCansEventWithState:@"SIP_NOT_LINKED" payloadDictionary:payload];
                return;
              }

              NSString *ext = credsData[@"extension"] ?: username;
              NSString *domainName = credsData[@"domain_name"] ?: domain;
              NSString *sipCredsHA1 = credsData[@"sip_creds"];

              // Persist token and domainUUID keyed by SIP address — required by forceSetPasswordBcrypt
              NSString *sipAddress = [NSString stringWithFormat:@"%@@%@", ext, domain];
              [[NSUserDefaults standardUserDefaults]
                  setObject:token
                     forKey:[NSString stringWithFormat:@"com.canscloud.accessToken.%@", sipAddress]];
              [[NSUserDefaults standardUserDefaults]
                  setObject:domainId
                     forKey:[NSString stringWithFormat:@"com.canscloud.domainUUID.%@", sipAddress]];
              // Same key as the token, letter for letter: checkSessionCansLoginWithCompletion:
              // finds both in one lookup.
              [[NSUserDefaults standardUserDefaults]
                  setObject:apiURL
                     forKey:[kCANSApiLoginURLKeyPrefix stringByAppendingString:sipAddress]];
              // Always overwritten, so a stale user can't survive a sign-in: a response without
              // a `user` dictionary removes the old one.
              CANSSignInUserStore *signInUserStore = [[CANSSignInUserStore alloc]
                  initWithDefaults:[NSUserDefaults standardUserDefaults]];
              [signInUserStore setSignInUser:[CANSSignInUserStore signInUserJSONFromUser:user]
                               forSipAddress:sipAddress];
              // Same identity `setupLinphoneWithExtension:` builds below (its realm, no port).
              NSString *identityDomain =
                  [[domainName componentsSeparatedByString:@":"] firstObject];
              [signInUserStore
                    setSignInAddress:sipAddress
                  forIdentityAddress:[NSString stringWithFormat:@"%@@%@", ext, identityDomain]];

              dispatch_async(dispatch_get_main_queue(), ^{
                [self setupLinphoneWithExtension:ext ha1:sipCredsHA1 domain:domainName port:@"8444" transport:@"tcp"];
              });
            }] resume];
      }] resume];
}

- (void)setupLinphoneWithExtension:(NSString *)extension
                               ha1:(NSString *)ha1
                            domain:(NSString *)domainName
                              port:(NSString *)port
                         transport:(NSString *)transportType {
  NSString *realm = [[domainName componentsSeparatedByString:@":"] firstObject];

  LinphoneAuthInfo *authInfo =
      linphone_auth_info_new(extension.UTF8String, NULL, NULL, ha1.UTF8String,
                             realm.UTF8String, realm.UTF8String);
  if (authInfo) {
    linphone_core_add_auth_info(theLinphoneCore, authInfo);
    linphone_auth_info_unref(authInfo);
  }

  LinphoneAccountParams *params =
      linphone_core_create_account_params(theLinphoneCore);
  NSString *identityStr =
      [NSString stringWithFormat:@"sip:%@@%@", extension, realm];
  LinphoneAddress *identity = linphone_address_new(identityStr.UTF8String);
  if (identity) {
    // Keep the port on the identity — px7.cans.cc (Flexisip, production edge)
    // 503s on REGISTER without it. Unlike Android, don't strip it here; a
    // port-less identity was tried as a fix for a separate chat crash and
    // reverted after it broke REGISTER on this edge.
    linphone_address_set_port(identity, (int)[port integerValue]);
    linphone_account_params_set_identity_address(params, identity);
  }

  NSString *serverAddr = [NSString
      stringWithFormat:@"sip:%@:%@;transport=%@", realm, port, transportType];
  LinphoneAddress *server = linphone_address_new(serverAddr.UTF8String);
  if (server) {
    linphone_account_params_set_server_address(params, server);
  }

  linphone_account_params_enable_register(params, TRUE);
  linphone_account_params_set_contact_uri_parameters(params, "app-login-type=cans");

  LinphoneAccount *account = linphone_core_create_account(theLinphoneCore, params);
  if (account) {
    linphone_core_add_account(theLinphoneCore, account);
    linphone_core_set_default_account(theLinphoneCore, account);

    // Set conferenceFactoryUri via the ProxyConfig layer (Account API in SDK 5.4
    // does not expose this directly; ProxyConfig is the underlying representation).
    NSString *confFactoryUri = [NSString stringWithFormat:@"sip:conference-factory@%@", realm];
    const bctbx_list_t *proxies = linphone_core_get_proxy_config_list(theLinphoneCore);
    const bctbx_list_t *last = bctbx_list_last_elem(proxies);
    if (last) {
      LinphoneProxyConfig *pc = (LinphoneProxyConfig *)last->data;
      linphone_proxy_config_set_conference_factory_uri(pc, confFactoryUri.UTF8String);
      NSLog(@"[LinphoneManager] conferenceFactoryUri set: %@", confFactoryUri);
    }
  }

  if (identity)
    linphone_address_unref(identity);
  if (server)
    linphone_address_unref(server);
  if (params)
    linphone_account_params_unref(params);

  linphone_core_refresh_registers(theLinphoneCore);
}

- (BOOL)isVideoCall {
  if (!theLinphoneCore)
    return NO;

  LinphoneCall *currentCall = linphone_core_get_current_call(theLinphoneCore);
  if (!currentCall) {
    const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
    if (calls != NULL) {
      currentCall = (LinphoneCall *)calls->data;
    }
  }

  if (currentCall) {
    const LinphoneCallParams *remoteParams =
        linphone_call_get_remote_params(currentCall);
    if (remoteParams) {
      bool isVideoEnabled = linphone_call_params_video_enabled(remoteParams);
      LinphoneMediaDirection videoDirection =
          linphone_call_params_get_video_direction(remoteParams);

      if (isVideoEnabled && videoDirection != LinphoneMediaDirectionInactive) {
        return YES;
      }
    }
  }
  return NO;
}

- (BOOL)isRemoteVideoEnabled {
    if (!theLinphoneCore) return NO;
    LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
    if (!call) return NO;

    const LinphoneCallParams *remoteParams = linphone_call_get_remote_params(call);
    // linphone_call_get_current_params refreshes live media stats and crashes when called
    // during a camera switch (filter graph is in teardown). linphone_call_get_params returns
    // the negotiated SIP params without touching the media pipeline — safe at any call state.
    const LinphoneCallParams *currentParams = linphone_call_get_params(call);

    BOOL remoteHasVideo = remoteParams ? linphone_call_params_video_enabled(remoteParams) : NO;
    LinphoneMediaDirection remoteDir = remoteParams
        ? linphone_call_params_get_video_direction(remoteParams)
        : LinphoneMediaDirectionInactive;
    BOOL remoteIsSending = remoteHasVideo &&
        (remoteDir == LinphoneMediaDirectionSendOnly || remoteDir == LinphoneMediaDirectionSendRecv);

    BOOL currentHasVideo = currentParams ? linphone_call_params_video_enabled(currentParams) : NO;
    LinphoneMediaDirection currentDir = currentParams
        ? linphone_call_params_get_video_direction(currentParams)
        : LinphoneMediaDirectionInactive;
    BOOL weAreReceiving = currentHasVideo &&
        (currentDir == LinphoneMediaDirectionRecvOnly || currentDir == LinphoneMediaDirectionSendRecv);

    return remoteIsSending && weAreReceiving;
}

- (NSDictionary *)getRemoteVideoStats {
    if (!theLinphoneCore) return nil;
    LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
    if (!call) return nil;

    // Linphone 5.4 CallStats has no receiveFramerate — use downloadBandwidth as proxy.
    LinphoneCallStats *stats = linphone_call_get_stats(call, LinphoneStreamTypeVideo);
    float downloadBandwidth = stats ? linphone_call_stats_get_download_bandwidth(stats) : 0.0f;

    return @{@"fps": @(0.0), @"bitrate": @(downloadBandwidth)};
}

// Returns the Linphone camera name string for the front-facing camera, or nil if not found.
// AVCaptureDevice for front-position devices and matching their uniqueID against Linphone's list.
- (NSString *)frontCameraNameForLinphone {
    if (!theLinphoneCore) return nil;
    NSMutableArray<NSString *> *frontIDs = [NSMutableArray array];
    if (@available(iOS 10.0, *)) {
        AVCaptureDeviceDiscoverySession *session = [AVCaptureDeviceDiscoverySession
            discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera]
                                  mediaType:AVMediaTypeVideo
                                   position:AVCaptureDevicePositionFront];
        for (AVCaptureDevice *dev in session.devices) {
            [frontIDs addObject:dev.uniqueID];
        }
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        for (AVCaptureDevice *dev in [AVCaptureDevice devicesWithMediaType:AVMediaTypeVideo]) {
            if (dev.position == AVCaptureDevicePositionFront) {
                [frontIDs addObject:dev.uniqueID];
            }
        }
#pragma clang diagnostic pop
    }
    if (frontIDs.count == 0) return nil;
    const char **cameras = linphone_core_get_video_devices(theLinphoneCore);
    if (!cameras) return nil;
    for (int i = 0; cameras[i] != NULL; i++) {
        NSString *camStr = [NSString stringWithUTF8String:cameras[i]];
        for (NSString *uid in frontIDs) {
            if ([camStr containsString:uid]) {
                NSLog(@"[LinphoneManager] frontCameraNameForLinphone: matched camera=%@", camStr);
                return camStr;
            }
        }
    }
    NSLog(@"[LinphoneManager] frontCameraNameForLinphone: no front camera matched in Linphone list");
    return nil;
}

// Returns the Linphone camera name for the back-facing camera, or nil.
- (NSString *)backCameraNameForLinphone {
    if (!theLinphoneCore) return nil;
    NSMutableArray<NSString *> *backIDs = [NSMutableArray array];
    if (@available(iOS 10.0, *)) {
        AVCaptureDeviceDiscoverySession *session = [AVCaptureDeviceDiscoverySession
            discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera]
                                  mediaType:AVMediaTypeVideo
                                   position:AVCaptureDevicePositionBack];
        for (AVCaptureDevice *dev in session.devices) {
            [backIDs addObject:dev.uniqueID];
        }
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        for (AVCaptureDevice *dev in [AVCaptureDevice devicesWithMediaType:AVMediaTypeVideo]) {
            if (dev.position == AVCaptureDevicePositionBack) {
                [backIDs addObject:dev.uniqueID];
            }
        }
#pragma clang diagnostic pop
    }
    if (backIDs.count == 0) return nil;
    const char **cameras = linphone_core_get_video_devices(theLinphoneCore);
    if (!cameras) return nil;
    for (int i = 0; cameras[i] != NULL; i++) {
        NSString *camStr = [NSString stringWithUTF8String:cameras[i]];
        for (NSString *uid in backIDs) {
            if ([camStr containsString:uid]) {
                NSLog(@"[LinphoneManager] backCameraNameForLinphone: matched camera=%@", camStr);
                return camStr;
            }
        }
    }
    NSLog(@"[LinphoneManager] backCameraNameForLinphone: no back camera matched in Linphone list");
    return nil;
}

- (void)switchCamera {
  if (!theLinphoneCore)
    return;

  const char *currentDevice = linphone_core_get_video_device(theLinphoneCore);
  if (!currentDevice)
    return;

  NSString *currentStr = [NSString stringWithUTF8String:currentDevice];
  NSString *newDeviceStr = nil;

  NSString *frontName = [self frontCameraNameForLinphone];
  NSString *backName  = [self backCameraNameForLinphone];

  BOOL currentIsFront = frontName && [currentStr isEqualToString:frontName];
  if (currentIsFront) {
    newDeviceStr = backName;
  } else {
    newDeviceStr = frontName;
  }

  if (!newDeviceStr) {
    const char **cameras = linphone_core_get_video_devices(theLinphoneCore);
    if (cameras) {
      for (int i = 0; cameras[i] != NULL; i++) {
        if (strcmp(cameras[i], currentDevice) != 0 &&
            strstr(cameras[i], "StaticImage") == NULL) {
          newDeviceStr = [NSString stringWithUTF8String:cameras[i]];
          break;
        }
      }
    }
  }

  if (newDeviceStr) {
    // Local camera swap only. linphone_core_set_video_device dispatches into
    // _video_stream_change_camera which reconfigures the local capture pipeline
    // Local camera swap only — no linphone_call_update, no SIP renegotiation.
    // IosPlatformHelpers drives iterate on the main thread; switchCamera is also
    // called on the main thread (NativeModuleiOS.methodQueue), so this direct
    // call is already serialized with iterate. No dispatch needed.
    linphone_core_set_video_device(theLinphoneCore, [newDeviceStr UTF8String]);
  }
}

- (void)makeVideoCall:(NSString *)phoneNumber {
  if (!theLinphoneCore || !phoneNumber)
    return;

  NSLog(@"[LinphoneManager] makeVideoCall: %@", phoneNumber);
  // Dispatch on the main queue — linphone_core_iterate runs on the main thread via NSTimer;
  // calling linphone_core_* from any other queue introduces races (core is not thread-safe).
  NSString *phoneCopy = [phoneNumber copy];
  __weak typeof(self) weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!theLinphoneCore) return;
    NSString *frontName = [self frontCameraNameForLinphone];
    if (frontName) {
      NSLog(@"[LinphoneManager] makeVideoCall: selecting front camera=%@", frontName);
      linphone_core_set_video_device(theLinphoneCore, [frontName UTF8String]);
    }
    // Re-enable capture/display/preview in case a previous call left them disabled (background state).
    linphone_core_enable_video_capture(theLinphoneCore, YES);
    linphone_core_enable_video_display(theLinphoneCore, YES);
    linphone_core_enable_video_preview(theLinphoneCore, YES);
    linphone_core_enable_self_view(theLinphoneCore, YES);

    LinphoneAddress *addr =
        linphone_core_interpret_url(theLinphoneCore, [phoneCopy UTF8String]);
    if (!addr)
      return;

    LinphoneCallParams *params =
        linphone_core_create_call_params(theLinphoneCore, NULL);
    linphone_call_params_enable_video(params, TRUE);
    linphone_call_params_enable_audio(params, TRUE);

    linphone_core_invite_address_with_params(theLinphoneCore, addr, params);
    linphone_call_params_unref(params);
    linphone_address_unref(addr);

    // makeVideoCall bypasses CallKit; provider(_:didActivate:) never fires, so the
    // ProviderDelegate speaker-override is unreachable. StreamsRunning is the primary
    // route trigger; 800ms + 2000ms delayed passes cover late pipeline settlement.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      if (!theLinphoneCore) return;
      typeof(weakSelf) strongSelf = weakSelf;
      if (strongSelf && ![strongSelf isBluetoothAudioRouteAvailable]) {
        [strongSelf routeAudioToSpeaker];
      }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      if (!theLinphoneCore) return;
      typeof(weakSelf) strongSelf = weakSelf;
      if (strongSelf && ![strongSelf isBluetoothAudioRouteAvailable] && ![strongSelf isSpeakerEnabled]) {
        [strongSelf routeAudioToSpeaker];
      }
    });
  });
}

- (void)acceptVideoCall {
  NSLog(@"[LinphoneManager][VideoCall] acceptVideoCall called");
  if (!theLinphoneCore)
    return;

  // Select front camera before accepting — iOS Linphone defaults to back camera.
  NSString *frontName = [self frontCameraNameForLinphone];
  if (frontName) {
    NSLog(@"[LinphoneManager][VideoCall] acceptVideoCall: selecting front camera=%@", frontName);
    linphone_core_set_video_device(theLinphoneCore, [frontName UTF8String]);
  }

  LinphoneCall *currentCall = linphone_core_get_current_call(theLinphoneCore);
  if (!currentCall) {
    const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
    if (calls != NULL) {
      currentCall = (LinphoneCall *)calls->data;
    }
  }

  if (currentCall) {
    // Release the .playback ringtone session before Linphone reconfigures
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"CansCallAnsweredByUser"
        object:nil];
    // Configure AVAudioSession category/mode (.playAndRecord + .voiceChat)
    CansBase *cansBase = [CansBase new];
    [cansBase configureLinphoneAudioSession];

    // Dispatch on the main queue — linphone_core_iterate runs on the main thread via NSTimer;
    // calling linphone_core_* / linphone_call_* from any other queue risks races (core is not thread-safe).
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      LinphoneCallParams *params =
          linphone_core_create_call_params(theLinphoneCore, currentCall);
      linphone_call_params_enable_video(params, TRUE);
      linphone_call_accept_with_params(currentCall, params);
      linphone_call_params_unref(params);

      // Foreground direct-SIP path; CallKit never fires provider(_:didActivate:).
      // 600ms + 1500ms delayed passes survive Linphone's post-accept audio reconfiguration.
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), ^{
        if (!theLinphoneCore) return;
        typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf && ![strongSelf isBluetoothAudioRouteAvailable]) {
          [strongSelf routeAudioToSpeaker];
        }
      });
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), ^{
        if (!theLinphoneCore) return;
        typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf && ![strongSelf isBluetoothAudioRouteAvailable] && ![strongSelf isSpeakerEnabled]) {
          [strongSelf routeAudioToSpeaker];
        }
      });
    });
  }
}

- (void)setVideoWindowsWithRemoteView:(UIView *)remoteView
                            localView:(UIView *)localView {
  NSLog(@"[LinphoneManager][VideoCall] setVideoWindowsWithRemoteView: remote=%@ local=%@", remoteView, localView);
  if (!theLinphoneCore)
    return;

  // Always apply, even if remoteView is nil. Passing NULL clears the old window ID,
  // preventing mediastreamer2 from hitting a dangling UIView and causing an
  // EXC_BAD_ACCESS crash on rejoin (e.g., via setVideoEnabled:).
  linphone_core_set_native_video_window_id(theLinphoneCore,
                                           remoteView ? (__bridge void *)remoteView : NULL);

  // Disable preview first to force ogl_display teardown, so binding creates
  // a fresh instance and unbinding (localView == nil) actually releases it.
  linphone_core_enable_video_preview(theLinphoneCore, NO);
  linphone_core_set_native_preview_window_id(theLinphoneCore,
                                             localView ? (__bridge void *)localView : NULL);
  if (localView) {
    linphone_core_enable_video_capture(theLinphoneCore, YES);
    linphone_core_enable_video_preview(theLinphoneCore, YES);
  }
  NSLog(@"[LinphoneManager][VideoCall] video=%@ preview=%@",
        remoteView ? @"bound" : @"cleared", localView ? @"bound" : @"cleared");
}

- (void)acceptCall {
  NSLog(@"[LinphoneManager] acceptCall called (foreground path)");
  if (!theLinphoneCore)
    return;

  LinphoneCall *currentCall = linphone_core_get_current_call(theLinphoneCore);
  if (!currentCall) {
    const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
    if (calls != NULL) {
      currentCall = (LinphoneCall *)calls->data;
    }
  }

  if (currentCall) {
    // Release the .playback ringtone session before Linphone reconfigures
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"CansCallAnsweredByUser"
        object:nil];
    // Configure AVAudioSession category/mode (.playAndRecord + .voiceChat) now —
    CansBase *cansBase = [CansBase new];
    [cansBase configureLinphoneAudioSession];

    LinphoneCallParams *params =
        linphone_core_create_call_params(theLinphoneCore, currentCall);
    linphone_call_params_enable_video(params, FALSE);
    linphone_call_accept_with_params(currentCall, params);
    linphone_call_params_unref(params);
  }
}

- (void)setVideoEnabled:(BOOL)enabled {
    if (!theLinphoneCore) return;
    LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
    if (!call) {
        const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
        if (calls != NULL) call = (LinphoneCall *)calls->data;
    }
    if (!call) {
        NSLog(@"[LinphoneManager] setVideoEnabled: no active call, enabled=%d", enabled);
        return;
    }

    // Switch video device — avoids SDP renegotiation (no re-INVITE, no flicker).
    // StaticImage collapses UL to ~20 kbps so remote FPS polling can detect camera-off.
    // isVideoCaptureEnabled=false alone keeps the encoder on the last frozen frame (~1000 kbps),
    // which the remote's bitrate threshold cannot distinguish from live video.
    NSLog(@"[LinphoneManager][VideoCall] setVideoEnabled: enabled=%d, switching device", enabled);
    if (enabled) {
        NSString *targetCamera = [self frontCameraNameForLinphone];
        if (!targetCamera) {
            // Fallback: first non-StaticImage camera
            const char **cameras = linphone_core_get_video_devices(theLinphoneCore);
            if (cameras) {
                for (int i = 0; cameras[i] != NULL; i++) {
                    if (strstr(cameras[i], "StaticImage") == NULL) {
                        targetCamera = [NSString stringWithUTF8String:cameras[i]];
                        break;
                    }
                }
            }
        }
        if (targetCamera) {
            NSLog(@"[LinphoneManager][VideoCall] setVideoEnabled: switching to camera=%@", targetCamera);
            linphone_core_set_video_device(theLinphoneCore, [targetCamera UTF8String]);
        }
        // Cycle capture off→on to force Linphone to open the hardware camera
        // against the already-bound preview surface.
        linphone_core_enable_video_capture(theLinphoneCore, NO);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (theLinphoneCore) {
                linphone_core_enable_video_capture(theLinphoneCore, YES);
                NSLog(@"[LinphoneManager][VideoCall] setVideoEnabled: video capture re-enabled");
            }
        });
    } else {
        NSLog(@"[LinphoneManager][VideoCall] setVideoEnabled: switching to StaticImage");
        linphone_core_set_video_device(theLinphoneCore, "StaticImage: Static picture");
        linphone_core_enable_video_capture(theLinphoneCore, NO);
    }

    // Primary: notify remote peer via SIP INFO
    LinphoneContent *content = linphone_factory_create_content(linphone_factory_get());
    linphone_content_set_type(content, "application");
    linphone_content_set_subtype(content, "cans-video-state");
    linphone_content_set_utf8_text(content, enabled ? "video=on" : "video=off");

    LinphoneInfoMessage *info = linphone_core_create_info_message(theLinphoneCore);
    linphone_info_message_set_content(info, content);
    linphone_call_send_info_message(call, info);

    linphone_content_unref(content);
    NSLog(@"[LinphoneManager] setVideoEnabled: %d, sent SIP INFO cans-video-state", enabled);

    // Fallback: SIP MESSAGE with X-CANS-CTRL — passes B2BUA proxies that drop SIP INFO
    // with custom Content-Types. callLog.remoteAddress is unaffected by B2BUA Contact rewriting.
    const LinphoneAddress *remoteAddr = linphone_call_log_get_remote_address(linphone_call_get_call_log(call));
    if (!remoteAddr) remoteAddr = linphone_call_get_remote_address(call);
    if (remoteAddr) {
        LinphoneChatRoom *room = linphone_core_get_chat_room(theLinphoneCore, remoteAddr);
        if (room) {
            const char *ctrlValue = enabled ? "video-state:on" : "video-state:off";
            LinphoneChatMessage *msg = linphone_chat_room_create_empty_message(room);
            linphone_chat_message_add_custom_header(msg, "X-CANS-CTRL", ctrlValue);
            linphone_chat_message_send(msg);
        }
    }
}

- (void)startVideoPreview {
  if (!theLinphoneCore) return;
  LinphoneCall *call = linphone_core_get_current_call(theLinphoneCore);
  if (call) {
    LinphoneCallState st = linphone_call_get_state(call);
    if (st == LinphoneCallEnd || st == LinphoneCallReleased || st == LinphoneCallError) return;
  }
  NSString *target = [self frontCameraNameForLinphone];
  if (!target) {
    // Fallback: first non-StaticImage camera
    const char **cameras = linphone_core_get_video_devices(theLinphoneCore);
    if (cameras) {
      for (int i = 0; cameras[i]; i++) {
        if (!strstr(cameras[i], "StaticImage")) {
          target = [NSString stringWithUTF8String:cameras[i]]; break;
        }
      }
    }
  }
  if (target) {
    NSLog(@"[LinphoneManager] startVideoPreview: selecting camera=%@", target);
    linphone_core_set_video_device(theLinphoneCore, [target UTF8String]);
  }
  // Cycle capture off→on to force Linphone to open the front camera hardware.
  linphone_core_enable_video_capture(theLinphoneCore, NO);
  linphone_core_enable_video_preview(theLinphoneCore, NO);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
    if (theLinphoneCore) {
      linphone_core_enable_video_capture(theLinphoneCore, YES);
      // enable_video_capture(YES) triggers Linphone's configureAudioSession(), resetting
      // overrideOutputAudioPort to .none. Re-apply speaker override only if Linphone
      // still reports Speaker (i.e., user hasn't manually changed routes).
      LinphoneCall *spCall = linphone_core_get_current_call(theLinphoneCore);
      if (spCall) {
        LinphoneAudioDevice *outDev = linphone_call_get_output_audio_device(spCall);
        if (outDev && linphone_audio_device_get_type(outDev) == LinphoneAudioDeviceTypeSpeaker) {
          NSError *spErr = nil;
          [[AVAudioSession sharedInstance]
              overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker
                                error:&spErr];
          NSLog(@"[LinphoneManager] startVideoPreview: re-applied speaker override after capture restart (err=%@)", spErr);
        }
      }
      // Cycle preview off→on so ogl_display is re-created against the current preview window ID.
      linphone_core_enable_video_preview(theLinphoneCore, NO);
      linphone_core_enable_video_preview(theLinphoneCore, YES);
    }
  });
  NSLog(@"[LinphoneManager] startVideoPreview done");
}

- (void)stopVideoPreview {
  if (!theLinphoneCore) return;
  linphone_core_enable_video_preview(theLinphoneCore, NO);
  linphone_core_set_native_video_window_id(theLinphoneCore, NULL);
  linphone_core_set_native_preview_window_id(theLinphoneCore, NULL);
  NSLog(@"[LinphoneManager] stopVideoPreview done");
}

- (int)conferenceDuration {
  if (!theLinphoneCore) return 0;
  LinphoneConference *conf = linphone_core_get_conference(theLinphoneCore);
  if (!conf) return 0;
  return (int)linphone_conference_get_duration(conf);
}

- (void)sendTextMessage:(NSString *)peerUri text:(NSString *)text requestId:(NSString *)requestId {
    if (!theLinphoneCore) return;

    // Use the account-aware helper (same one getChatHistoryJSON uses) so the ChatRoom
    // is always bound to the default account's identity/contact. The single-arg
    // linphone_core_get_chat_room(addr) can return a DB-restored room with no
    // account association, causing the outbound proxy to receive a MESSAGE with no
    // Contact header and an R-URI missing the proxy port — proxy drops it silently.
    LinphoneChatRoom *room = [self getOrCreateSpecificChatRoom:peerUri];

    if (!room) {
        // Mirror Android waitForRoomCreated failure path — emit NotDelivered so JS
        // can persist the message via FailedMessageUtils.
        NSLog(@"[LinphoneManager] sendTextMessage: failed to get chat room for %@", peerUri);
        if (requestId.length > 0) {
            NSDictionary *errDict = @{
                @"id":     requestId,
                @"status": @"NotDelivered",
                @"sender": @"me",
                @"type":   @"text",
                @"text":   text ?: @"",
            };
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:@"LinphoneMessageStateChanged"
                                  object:nil
                                userInfo:errDict];
            });
        }
        return;
    }

    LinphoneChatMessage *msg = linphone_chat_room_create_message(room, text.UTF8String);
    if (requestId) {
        linphone_chat_message_add_custom_header(msg, "X-Request-ID", requestId.UTF8String);
    }
    LinphoneChatMessageCbs *msgCbs = linphone_chat_message_get_callbacks(msg);
    if (msgCbs) {
        linphone_chat_message_cbs_set_msg_state_changed(msgCbs, lm_chat_msg_state_changed);
    }
    linphone_chat_message_send(msg);
}

- (void)sendImageMessage:(NSString *)peerUri filePath:(NSString *)filePath requestId:(NSString *)requestId {
    if (!theLinphoneCore) return;

    // See sendTextMessage above for the reason we route through getOrCreateSpecificChatRoom.
    LinphoneChatRoom *room = [self getOrCreateSpecificChatRoom:peerUri];

    if (!room) {
        // Mirror Android waitForRoomCreated failure path — emit NotDelivered.
        NSLog(@"[LinphoneManager] sendImageMessage: failed to get chat room for %@", peerUri);
        if (requestId.length > 0) {
            NSDictionary *errDict = @{
                @"id":     requestId,
                @"status": @"NotDelivered",
                @"sender": @"me",
                @"type":   @"image",
                @"text":   @"[Image]",
            };
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:@"LinphoneMessageStateChanged"
                                  object:nil
                                userInfo:errDict];
            });
        }
        return;
    }

    // Derive file extension for subtype (e.g. "jpeg", "png")
    NSString *ext = filePath.pathExtension.lowercaseString;
    if (ext.length == 0) ext = @"jpeg";

    LinphoneChatMessage *msg = linphone_chat_room_create_empty_message(room);
    LinphoneContent *content = linphone_factory_create_content(linphone_factory_get());
    linphone_content_set_type(content, "image");
    linphone_content_set_subtype(content, ext.UTF8String);
    linphone_content_set_name(content, filePath.lastPathComponent.UTF8String);
    linphone_content_set_file_path(content, filePath.UTF8String);
    linphone_chat_message_add_file_content(msg, content);
    if (requestId) {
        linphone_chat_message_add_custom_header(msg, "X-Request-ID", requestId.UTF8String);
        linphone_chat_message_add_custom_header(msg, "X-Local-Filename", filePath.lastPathComponent.UTF8String);
    }
    LinphoneChatMessageCbs *msgCbs = linphone_chat_message_get_callbacks(msg);
    if (msgCbs) {
        linphone_chat_message_cbs_set_msg_state_changed(msgCbs, lm_img_msg_state_changed);
        linphone_chat_message_cbs_set_file_transfer_progress_indication(msgCbs, lm_img_progress);
    }
    linphone_chat_message_send(msg);
    linphone_content_unref(content);
}

// Returns the plain-text body of a chat message using the non-deprecated content API.
// Iterates contents and reads the first text/plain part via linphone_content_is_text +
// linphone_content_get_utf8_text, avoiding the deprecated linphone_chat_message_get_text_content.
static NSString *lm_getMessageText(LinphoneChatMessage *msg) {
    const bctbx_list_t *contents = linphone_chat_message_get_contents(msg);
    for (const bctbx_list_t *cit = contents; cit != NULL; cit = cit->next) {
        LinphoneContent *content = (LinphoneContent *)cit->data;
        if (linphone_content_is_text(content)) {
            const char *txt = linphone_content_get_utf8_text(content);
            return [NSString stringWithUTF8String:txt ?: ""];
        }
    }
    return @"";
}

// Returns YES if the message contains any image or file-transfer content.
// Mirrors Android hasFileContent: content.isFileTransfer || content.type == "image".
// Uses strstr to match "image/jpeg", "image/png", etc., not just exact "image".
static BOOL lm_hasFileContent(LinphoneChatMessage *msg) {
    const bctbx_list_t *contents = linphone_chat_message_get_contents(msg);
    for (const bctbx_list_t *cit = contents; cit != NULL; cit = cit->next) {
        LinphoneContent *content = (LinphoneContent *)cit->data;
        if (linphone_content_is_file_transfer(content)) return YES;
        const char *ctype = linphone_content_get_type(content);
        if (ctype && strstr(ctype, "image")) return YES;
    }
    return NO;
}

// Forward declaration — lm_chatMessageStateToString is defined after this method.
static NSString *lm_chatMessageStateToString(LinphoneChatMessageState state);

- (NSString *)getChatRoomsJSON {
    if (!theLinphoneCore) return @"[]";
    const bctbx_list_t *rooms = linphone_core_get_chat_rooms(theLinphoneCore);
    NSMutableArray *roomsArray = [NSMutableArray array];

    for (const bctbx_list_t *it = rooms; it != NULL; it = it->next) {
        LinphoneChatRoom *room = (LinphoneChatRoom *)it->data;
        const LinphoneAddress *peer = linphone_chat_room_get_peer_address(room);

        NSMutableDictionary *roomDict = [NSMutableDictionary dictionary];
        const char *peerUsernameC = linphone_address_get_username(peer) ?: "";
        const char *peerDNC       = linphone_address_get_display_name(peer);
        NSString *peerUsernameStr = [NSString stringWithUTF8String:peerUsernameC];
        NSString *peerUriStr      = [NSString stringWithUTF8String:linphone_address_as_string_uri_only(peer) ?: ""];

        roomDict[@"phoneNumber"] = peerUsernameStr;
        roomDict[@"displayName"] = [NSString stringWithUTF8String:(peerDNC && strlen(peerDNC) > 0) ? peerDNC : peerUsernameC];
        roomDict[@"peerUri"]     = peerUriStr;

        // localUsername — used by NativeModuleiOS getChatRooms to filter rooms per active account,
        // mirrors Android: room.localAddress.username == currentUsername
        const LinphoneAddress *localAddr = linphone_chat_room_get_local_address(room);
        const char *localUsernameC = (localAddr && linphone_address_get_username(localAddr))
                                     ? linphone_address_get_username(localAddr) : "";
        roomDict[@"localUsername"] = [NSString stringWithUTF8String:localUsernameC];

        // isMuted — mirrors Android: room.hasBeenLeft() || !room.isReadOnly
        BOOL hasLeft    = (BOOL)linphone_chat_room_has_been_left(room);
        BOOL isReadOnly = (BOOL)linphone_chat_room_is_read_only(room);
        roomDict[@"isMuted"] = @(hasLeft || !isReadOnly);

        // isGroup — mirrors Android: room.currentParams?.isGroupEnabled ?: false
        const LinphoneChatRoomParams *roomParams = linphone_chat_room_get_current_params(room);
        roomDict[@"isGroup"] = @(roomParams ? (BOOL)linphone_chat_room_params_group_enabled(roomParams) : NO);

        // Walk history newest-first, skipping X-CANS-CTRL control messages.
        // Mirrors Android processChatRoomToMap: for (i in history.indices.reversed()) { if ctrlHeader.isNullOrEmpty } }
        LinphoneChatMessage *lastMsg = nil;
        const bctbx_list_t *history = linphone_chat_room_get_history(room, 0);
        NSMutableArray *histArray = [NSMutableArray array];
        for (const bctbx_list_t *hit = history; hit != NULL; hit = hit->next) {
            [histArray addObject:[NSValue valueWithPointer:hit->data]];
        }
        for (NSInteger i = (NSInteger)histArray.count - 1; i >= 0; i--) {
            LinphoneChatMessage *candidate = (LinphoneChatMessage *)((NSValue *)histArray[(NSUInteger)i]).pointerValue;
            const char *ctrlHdr = linphone_chat_message_get_custom_header(candidate, "X-CANS-CTRL");
            if (!ctrlHdr || strlen(ctrlHdr) == 0) {
                lastMsg = candidate;
                break;
            }
        }

        if (lastMsg) {
            NSString *lastMsgText = @"";
            NSString *lastMsgType = @"text";

            // Determine message type from content — mirrors Android:
            // firstContent.isFileTransfer || firstContent.type?.contains("image") == true
            const bctbx_list_t *contents = linphone_chat_message_get_contents(lastMsg);
            BOOL foundImage = NO;
            for (const bctbx_list_t *cit = contents; cit != NULL && !foundImage; cit = cit->next) {
                LinphoneContent *c = (LinphoneContent *)cit->data;
                const char *ctype = linphone_content_get_type(c);
                if ((ctype && strstr(ctype, "image") != NULL) || linphone_content_is_file_transfer(c)) {
                    lastMsgType = @"image";
                    lastMsgText = @"Sent an image";
                    foundImage  = YES;
                }
            }
            if (!foundImage) {
                lastMsgText = lm_getMessageText(lastMsg);
                // XML body signals a multimedia/RCS message — mirrors Android trim().startsWith("<?xml")
                if ([lastMsgText hasPrefix:@"<?xml"]) {
                    lastMsgText = @"Multimedia message";
                }
            }

            roomDict[@"lastMessage"]     = lastMsgText;
            roomDict[@"lastMessageType"] = lastMsgType;
            roomDict[@"timestamp"]       = @(linphone_chat_message_get_time(lastMsg) * 1000.0);
            roomDict[@"isMe"]            = @((BOOL)linphone_chat_message_is_outgoing(lastMsg));
            roomDict[@"status"]          = lm_chatMessageStateToString(linphone_chat_message_get_state(lastMsg));

            // Unread count with Android correction: ensure >= 1 when the last message is
            // incoming and has not been read yet (linphone count can lag behind actual state).
            NSInteger unreadCount = (NSInteger)linphone_chat_room_get_unread_messages_count(room);
            if (unreadCount == 0
                    && !linphone_chat_message_is_outgoing(lastMsg)
                    && !linphone_chat_message_is_read(lastMsg)) {
                unreadCount = 1;
            }
            roomDict[@"unreadCount"] = @(unreadCount);
        } else {
            // No non-control message found — emit safe defaults matching Android's else-branch.
            roomDict[@"lastMessage"]     = @"";
            roomDict[@"lastMessageType"] = @"text";
            roomDict[@"timestamp"]       = @(0.0);
            roomDict[@"isMe"]            = @NO;
            roomDict[@"status"]          = @"None";
            roomDict[@"unreadCount"]     = @(0);
        }

        [roomsArray addObject:roomDict];
    }

    NSData *data = [NSJSONSerialization dataWithJSONObject:roomsArray options:0 error:nil];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

// Map LinphoneChatMessageState → JS status string (mirrors Android ChatMessage.State.name)
static NSString *lm_chatMessageStateToString(LinphoneChatMessageState state) {
    switch (state) {
        case LinphoneChatMessageStateIdle:                   return @"Idle";
        case LinphoneChatMessageStateInProgress:             return @"InProgress";
        case LinphoneChatMessageStateDelivered:              return @"Delivered";
        case LinphoneChatMessageStateNotDelivered:           return @"NotDelivered";
        case LinphoneChatMessageStateFileTransferError:      return @"FileTransferError";
        case LinphoneChatMessageStateFileTransferInProgress: return @"FileTransferInProgress";
        case LinphoneChatMessageStateDisplayed:              return @"Displayed";
        case LinphoneChatMessageStateDeliveredToUser:        return @"DeliveredToUser";
        case LinphoneChatMessageStateFileTransferDone:       return @"FileTransferDone";
        default:                                             return @"Delivered";
    }
}

// Fires when a LinphoneChatRoom changes state.  Mirrors Android coreListener.onChatRoomStateChanged:
// when the room reaches Created or Instantiated, post LinphoneChatRoomCreated so NativeModuleiOS
// can emit event_refresh to JS (keeping the chat-list current without a manual pull-to-refresh).
static void linphone_iphone_chat_room_state_changed(LinphoneCore *lc,
                                                     LinphoneChatRoom *room,
                                                     LinphoneChatRoomState state) {
    if (state != LinphoneChatRoomStateCreated && state != LinphoneChatRoomStateInstantiated) return;

    const LinphoneAddress *peer = linphone_chat_room_get_peer_address(room);
    if (!peer) return;

    NSString *peerUri      = [NSString stringWithUTF8String:linphone_address_as_string_uri_only(peer) ?: ""];
    NSString *peerUsername = [NSString stringWithUTF8String:linphone_address_get_username(peer) ?: ""];

    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"LinphoneChatRoomCreated"
                          object:nil
                        userInfo:@{ @"peerUri":      peerUri,
                                    @"peerUsername": peerUsername }];
    });
}

// Three-stage fallback — mirrors Android getOrCreateSpecificChatRoom(peerUri).
// Stage 1: direct lookup by peer + local address (fast path for existing rooms).
// Stage 2: broader search with Basic ChatRoomParams (catches rooms not in the address index).
// Stage 3: create a new Basic one-to-one chat room when none exists.
// Returns nil only when the core is unavailable or the address cannot be parsed.
- (nullable LinphoneChatRoom *)getOrCreateSpecificChatRoom:(NSString *)peerUri {
    if (!theLinphoneCore || !peerUri.length) return nil;

    LinphoneAccount *defaultAccount = linphone_core_get_default_account(theLinphoneCore);
    if (!defaultAccount) return nil;
    const LinphoneAddress *localAddr =
        linphone_account_params_get_identity_address(linphone_account_get_params(defaultAccount));
    if (!localAddr) return nil;

    LinphoneAddress *remoteAddr = linphone_core_interpret_url(theLinphoneCore, peerUri.UTF8String);
    if (!remoteAddr) return nil;
    linphone_address_clean(remoteAddr);

    LinphoneChatRoom *room = nil;

    char *peerStr = linphone_address_as_string(remoteAddr);
    char *localStr = linphone_address_as_string(localAddr);
    const char *peerUserC = linphone_address_get_username(remoteAddr);
    const char *localUserC = linphone_address_get_username(localAddr);
    NSString *targetPeer  = peerUserC  ? [NSString stringWithUTF8String:peerUserC]  : @"";
    NSString *targetLocal = localUserC ? [NSString stringWithUTF8String:localUserC] : @"";
#if DEBUG
    // [SIP-AOR] grep both platforms — identity domains must match (AOR ≠ proxy host).
    NSLog(@"[SIP-AOR] getOrCreateSpecificChatRoom: peer=%s local=%s peerUser=%@ localUser=%@",
          peerStr ?: "?", localStr ?: "?", targetPeer, targetLocal);
#endif
    if (peerStr) ms_free(peerStr);
    if (localStr) ms_free(localStr);

    // Stage 0: iterate the full room list (same source as getChatRoomsJSON).
    // Stage 1/2 use address-equality which can miss rooms whose DB address has
    // extra SIP parameters (e.g., gr=, transport=) that linphone_address_clean
    // doesn't strip from the stored form.
    if (targetPeer.length > 0 && targetLocal.length > 0) {
        const bctbx_list_t *allRooms = linphone_core_get_chat_rooms(theLinphoneCore);
        for (const bctbx_list_t *rit = allRooms; rit != NULL; rit = rit->next) {
            LinphoneChatRoom *r = (LinphoneChatRoom *)rit->data;
            const LinphoneAddress *rPeer  = linphone_chat_room_get_peer_address(r);
            const LinphoneAddress *rLocal = linphone_chat_room_get_local_address(r);
            const char *rPeerU  = rPeer  ? linphone_address_get_username(rPeer)  : NULL;
            const char *rLocalU = rLocal ? linphone_address_get_username(rLocal) : NULL;
            const char *rPeerD  = rPeer  ? linphone_address_get_domain(rPeer)    : NULL;
            const char *rLocalD = rLocal ? linphone_address_get_domain(rLocal)   : NULL;
            const char *peerDomainC  = linphone_address_get_domain(remoteAddr);
            const char *localDomainC = linphone_address_get_domain(localAddr);
            if (rPeerU && rLocalU && rPeerD && rLocalD && peerUserC && localUserC && peerDomainC && localDomainC
                && strcmp(rPeerU, peerUserC) == 0
                && strcmp(rLocalU, localUserC) == 0
                && strcmp(rPeerD, peerDomainC) == 0
                && strcmp(rLocalD, localDomainC) == 0) {
                room = r;
                break;
            }
        }
#if DEBUG
        NSLog(@"[LinphoneManager] getOrCreateSpecificChatRoom: stage0=%p", room);
#endif
    }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // Stage 1: direct peer + local address lookup
    if (!room) {
        room = linphone_core_get_chat_room_2(theLinphoneCore, remoteAddr, localAddr);
#if DEBUG
        NSLog(@"[LinphoneManager] getOrCreateSpecificChatRoom: stage1=%p", room);
#endif
    }

    if (!room) {
        // Stage 2: broader search with Basic params
        LinphoneChatRoomParams *params = linphone_core_create_default_chat_room_params(theLinphoneCore);
        if (params) {
            linphone_chat_room_params_set_backend(params, LinphoneChatRoomBackendBasic);
            linphone_chat_room_params_enable_group(params, FALSE);
            bctbx_list_t *participants = bctbx_list_append(NULL, remoteAddr);
            room = linphone_core_search_chat_room(theLinphoneCore, params, localAddr, remoteAddr, participants);
            bctbx_list_free(participants);
            linphone_chat_room_params_unref(params);
        }
#if DEBUG
        NSLog(@"[LinphoneManager] getOrCreateSpecificChatRoom: stage2=%p", room);
#endif
    }

    if (!room) {
#if DEBUG
        // Stage 3: create a new Basic chat room
        NSLog(@"[LinphoneManager] getOrCreateSpecificChatRoom: stage3 creating new room (no existing room found)");
#endif
        LinphoneChatRoomParams *params = linphone_core_create_default_chat_room_params(theLinphoneCore);
        if (params) {
            linphone_chat_room_params_set_backend(params, LinphoneChatRoomBackendBasic);
            linphone_chat_room_params_enable_group(params, FALSE);
            bctbx_list_t *participants = bctbx_list_append(NULL, remoteAddr);
            room = linphone_core_create_chat_room_6(theLinphoneCore, params, localAddr, participants);
            bctbx_list_free(participants);
            linphone_chat_room_params_unref(params);
        }
#if DEBUG
        NSLog(@"[LinphoneManager] getOrCreateSpecificChatRoom: stage3=%p", room);
#endif
    }
#pragma clang diagnostic pop

    linphone_address_unref(remoteAddr);

    return room;
}

- (NSString *)getChatHistoryJSON:(NSString *)peerUri {
    if (!theLinphoneCore) return @"[]";

    // Use getOrCreateSpecificChatRoom so history loads for first-contact peers (room may
    // not exist yet when the other side sent first).  Mirrors Android getChatHistory which
    // calls getOrCreateSpecificChatRoom before iterating room.getHistory(0).
    LinphoneChatRoom *room = [self getOrCreateSpecificChatRoom:peerUri];
    NSLog(@"[LinphoneManager] getChatHistoryJSON: peerUri=%@ room=%p", peerUri, room);
    NSMutableArray *messagesArray = [NSMutableArray array];

    if (room) {
        // Opening the chat detail screen is the read event; mark_as_read belongs here,
        // not in the resolver (send paths must not clear unread as a side effect).
        linphone_chat_room_mark_as_read(room);

        const bctbx_list_t *history = linphone_chat_room_get_history(room, 0);
        int historyCount = (int)bctbx_list_size(history);
        const LinphoneAddress *peerAddr = linphone_chat_room_get_peer_address(room);
        NSString *chatWith = [NSString stringWithUTF8String:linphone_address_get_username(peerAddr) ?: ""];
        NSLog(@"[LinphoneManager] getChatHistoryJSON: room=%p peer=%@ historyCount=%d", room, chatWith, historyCount);

        for (const bctbx_list_t *it = history; it != NULL; it = it->next) {
            LinphoneChatMessage *msg = (LinphoneChatMessage *)it->data;

            // Skip X-CANS-CTRL control messages (camera-state signals) — never show in chat UI.
            const char *ctrlHdr = linphone_chat_message_get_custom_header(msg, "X-CANS-CTRL");
            if (ctrlHdr && strlen(ctrlHdr) > 0) continue;

            // ── id: prefer X-Request-ID header, fallback to native messageId ──
            const char *requestIdC = linphone_chat_message_get_custom_header(msg, "X-Request-ID");
            NSString *msgId;
            if (requestIdC && strlen(requestIdC) > 0) {
                msgId = [NSString stringWithUTF8String:requestIdC];
            } else {
                const char *nativeIdC = linphone_chat_message_get_message_id(msg);
                if (nativeIdC && strlen(nativeIdC) > 0) {
                    msgId = [NSString stringWithUTF8String:nativeIdC];
                } else {
                    msgId = [NSString stringWithFormat:@"msg_%ld_%p",
                             (long)linphone_chat_message_get_time(msg), msg];
                }
            }

            // ── text and image content ──
            NSString *textContent = lm_getMessageText(msg);
            BOOL isImage = lm_hasFileContent(msg);
            NSString *imagePath = @"";

            if (isImage) {
                const bctbx_list_t *contents = linphone_chat_message_get_contents(msg);
                for (const bctbx_list_t *cit = contents; cit != NULL; cit = cit->next) {
                    LinphoneContent *content = (LinphoneContent *)cit->data;
                    const char *fp = linphone_content_get_file_path(content);
                    if (fp && strlen(fp) > 0) {
                        imagePath = [NSString stringWithFormat:@"file://%s", fp];
                        break;
                    }
                }
            }

            // Treat XML file-info body (legacy SIP file-transfer) as image
            if (!isImage && [textContent hasPrefix:@"<?xml"] && [textContent containsString:@"file-info"]) {
                isImage = YES;
                textContent = @"";
            }

            NSMutableDictionary *msgDict = [NSMutableDictionary dictionary];
            msgDict[@"id"]        = msgId;
            msgDict[@"timestamp"] = @(linphone_chat_message_get_time(msg) * 1000.0);
            msgDict[@"sender"]    = linphone_chat_message_is_outgoing(msg) ? @"me" : @"other";
            msgDict[@"isRead"]    = @(linphone_chat_message_is_read(msg));
            msgDict[@"status"]    = lm_chatMessageStateToString(linphone_chat_message_get_state(msg));
            msgDict[@"chatWith"]  = chatWith;
            if (isImage) {
                msgDict[@"type"]     = @"image";
                msgDict[@"text"]     = @"[Image]";
                msgDict[@"imageUri"] = imagePath;
            } else {
                msgDict[@"type"]     = @"text";
                msgDict[@"text"]     = textContent;
                msgDict[@"imageUri"] = @"";
            }

            [messagesArray addObject:msgDict];
        }
    }

    NSData *data = [NSJSONSerialization dataWithJSONObject:messagesArray options:0 error:nil];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"[]";
}

- (void)deleteMessage:(NSString *)peerUri msgId:(NSString *)msgId {
    if (!theLinphoneCore || !peerUri || !msgId) return;

    // Route through the account-aware helper (see sendTextMessage above) rather than
    // the single-arg linphone_core_get_chat_room(addr), which resolves by peer address
    // alone and can return a stale/duplicate basic chatroom left over from a different
    // local account on this device — deleting from the wrong room's history.
    LinphoneChatRoom *room = [self getOrCreateSpecificChatRoom:peerUri];
    if (room) {
        const bctbx_list_t *history = linphone_chat_room_get_history(room, 0);
        for (const bctbx_list_t *it = history; it != NULL; it = it->next) {
            LinphoneChatMessage *msg = (LinphoneChatMessage *)it->data;
            const char *header = linphone_chat_message_get_custom_header(msg, "X-Request-ID");
            if (header && [[NSString stringWithUTF8String:header] isEqualToString:msgId]) {
                linphone_chat_room_delete_message(room, msg);
                NSLog(@"[LinphoneManager] deleteMessage: deleted msgId=%@", msgId);
                break;
            }
        }
    }
}

- (void)markAsRead:(NSString *)peerUri {
    if (!theLinphoneCore || !peerUri) return;

    LinphoneChatRoom *room = [self getOrCreateSpecificChatRoom:peerUri];
    if (room) linphone_chat_room_mark_as_read(room);
}

// Mirrors Android NativeModuleAndroid.chatCleanupAll.
// Deletes all chat rooms + history and clears call logs.
// FailedMessageUtils.clearAllFailedMessages is called by NativeModuleiOS before this.
- (void)chatCleanupAll {
    if (!theLinphoneCore) return;
    // Collect room pointers before iterating (list can change during deletion).
    NSMutableArray *roomPtrs = [NSMutableArray array];
    const bctbx_list_t *rooms = linphone_core_get_chat_rooms(theLinphoneCore);
    for (const bctbx_list_t *it = rooms; it != NULL; it = it->next) {
        [roomPtrs addObject:[NSValue valueWithPointer:it->data]];
    }
    for (NSValue *v in roomPtrs) {
        LinphoneChatRoom *room = (LinphoneChatRoom *)v.pointerValue;
        linphone_chat_room_delete_history(room);
        linphone_core_delete_chat_room(theLinphoneCore, room);
    }
    linphone_core_clear_call_logs(theLinphoneCore);
    NSLog(@"[LinphoneManager] chatCleanupAll: deleted %lu rooms, cleared call logs",
          (unsigned long)roomPtrs.count);
}

- (void)configureChatSettings:(NSString *)username {
    if (!theLinphoneCore) {
        NSLog(@"[LinphoneManager] configureChatSettings: core not ready, skipping");
        return;
    }

    NSString *currentUser = (username && username.length > 0) ? username : @"default";
    NSString *dbName = [NSString stringWithFormat:@"%@-chats.db", currentUser];
    NSString *dbPath = [LinphoneManager dataFile:dbName];

    NSLog(@"[LinphoneManager] configureChatSettings: user=%@, dbPath=%@", currentUser, dbPath);

    LinphoneConfig *config = linphone_core_get_config(theLinphoneCore);
    if (!config) return;

    // Update per-user chat DB path (takes effect on next core start if changed mid-session)
    const char *currentUri = linphone_config_get_string(config, "storage", "uri", "");
    NSString *currentUriStr = currentUri ? [NSString stringWithUTF8String:currentUri] : @"";
    if (![currentUriStr isEqualToString:dbPath]) {
        NSLog(@"[LinphoneManager] configureChatSettings: updating DB path: %@ → %@", currentUriStr, dbPath);
        linphone_config_set_string(config, "storage", "uri", dbPath.UTF8String);
        linphone_config_set_string(config, "misc", "chat_database_path", dbPath.UTF8String);
        linphone_config_set_string(config, "call_logs", "database_path", dbPath.UTF8String);
    }

    // Chat persistence settings.
    linphone_config_set_int(config, "misc", "hide_empty_chat_rooms", 0);
    linphone_config_set_int(config, "misc", "load_chat_rooms_from_db", 1);
    linphone_config_set_int(config, "misc", "store_chat_logs", 1);
    linphone_config_set_int(config, "misc", "chat_rooms_enabled", 1);
    linphone_config_set_int(config, "misc", "hide_chat_rooms_from_removed_proxies", 0);
    linphone_config_set_int(config, "misc", "group_chat_supported", 0);
    linphone_config_set_int(config, "sip", "check_incoming_request_uri", 1);
    linphone_config_set_string(config, "sip", "save_headers", "To, Diversion, Contact, X-Voicemail");
    linphone_config_set_string(config, "misc", "file_transfer_protocol", "https");
    linphone_core_set_file_transfer_server(theLinphoneCore, "https://files.linphone.org/http-file-transfer-server/hft.php");

    // Video configuration
    linphone_config_set_int(config, "video", "enabled", 1);
    linphone_config_set_int(config, "video", "capture_enabled", 1);
    linphone_config_set_int(config, "video", "display_enabled", 1);
    linphone_config_set_int(config, "video", "self_view", 1);

    linphone_config_sync(config);

    // Apply video settings directly to running core
    linphone_core_enable_video_capture(theLinphoneCore, TRUE);
    linphone_core_enable_video_display(theLinphoneCore, TRUE);

    NSLog(@"[LinphoneManager] configureChatSettings: done for user=%@", currentUser);
}

- (NSString *)getSignInUser:(NSString *)sipAddress {
    return [[[CANSSignInUserStore alloc] initWithDefaults:[NSUserDefaults standardUserDefaults]]
        signInUserForSipAddress:sipAddress];
}

- (BOOL)coreHasAccountWithUsername:(NSString *)username domain:(NSString *)domain {
  if (!theLinphoneCore) return NO;
  for (const bctbx_list_t *it = linphone_core_get_account_list(theLinphoneCore); it; it = it->next) {
    const LinphoneAddress *identity =
        linphone_account_params_get_identity_address(linphone_account_get_params((LinphoneAccount *)it->data));
    const char *u = identity ? linphone_address_get_username(identity) : NULL;
    const char *d = identity ? linphone_address_get_domain(identity) : NULL;
    if (u && d && [username isEqualToString:@(u)] && [domain caseInsensitiveCompare:@(d)] == NSOrderedSame) {
      return YES;
    }
  }
  return NO;
}

- (void)removeAccountAll {
  // Main thread, like removeAccountAtIndex: — _accountsPendingRemoval and the Core are main-only.
  void (^work)(void) = ^{
    [[[CANSSignInUserStore alloc] initWithDefaults:[NSUserDefaults standardUserDefaults]]
        removeAllSignInData];
    NSDictionary<NSString *, NSValue *> *pending = [self->_accountsPendingRemoval copy];
    [self->_accountsPendingRemoval removeAllObjects];
    [self->_accountsUnregistering removeAllObjects];
    [self->_accountsClearedAfterRemoval removeAllObjects];
    [pending enumerateKeysAndObjectsUsingBlock:^(NSString *identityNS, NSValue *value, BOOL *stop) {
      linphone_account_unref((LinphoneAccount *)value.pointerValue);
      // A host waiting for this removal must still get its settled notification.
      [self postAccountRemovalSettled:identityNS cleared:NO];
    }];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    for (NSString *key in defaults.dictionaryRepresentation.allKeys) {
      if ([key hasPrefix:kCANSApiLoginURLKeyPrefix]) [defaults removeObjectForKey:key];
    }
    if (!theLinphoneCore) return;
    [self chatCleanupAll];

    // Noted before the clear: clear_accounts keeps the auth info, which would leave every
    // account's credential (HA1, or the plain password of a raw SIP login) in the config.
    NSMutableArray<NSArray<NSString *> *> *removed = [NSMutableArray array];
    for (const bctbx_list_t *it = linphone_core_get_account_list(theLinphoneCore); it; it = it->next) {
      const LinphoneAddress *identity =
          linphone_account_params_get_identity_address(linphone_account_get_params((LinphoneAccount *)it->data));
      const char *u = identity ? linphone_address_get_username(identity) : NULL;
      const char *d = identity ? linphone_address_get_domain(identity) : NULL;
      if (u && d && strlen(u) > 0 && strlen(d) > 0) {
        [removed addObject:@[ [NSString stringWithUTF8String:u], [NSString stringWithUTF8String:d] ]];
      }
    }
    linphone_core_clear_accounts(theLinphoneCore);
    if (removed.count == 0) return;

    // After the same grace as removeAccountNow:, so the unregisters' 401 can still be answered.
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAccountRemovalAuthGraceSec * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
          if (!theLinphoneCore) return;
          for (NSArray<NSString *> *pair in removed) {
            // Signed in again within the grace: that account needs this auth info to register.
            if ([self coreHasAccountWithUsername:pair[0] domain:pair[1]]) continue;
            const LinphoneAuthInfo *ai = linphone_core_find_auth_info(
                theLinphoneCore, NULL, pair[0].UTF8String, pair[1].UTF8String);
            if (ai) linphone_core_remove_auth_info(theLinphoneCore, ai);
          }
          linphone_config_sync(linphone_core_get_config(theLinphoneCore));
          NSLog(@"[CansConnect] removeAccountAll: auth info removed for %lu account(s)",
                (unsigned long)removed.count);
        });
  };
  if ([NSThread isMainThread]) {
    work();
  } else {
    dispatch_async(dispatch_get_main_queue(), work);
  }
}

#pragma mark - Chat Callbacks

/// New unique `Documents/ReceivedFiles/<UUID>.<ext>` path for a download; keeps the extension only if it's a known image type (else jpeg).
static NSString *LMReceivedFilePath(NSString *senderFileName) {
  static NSSet<NSString *> *allowed;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    allowed = [NSSet setWithArray:@[ @"jpg", @"jpeg", @"png", @"gif", @"heic", @"webp" ]];
  });
  NSString *ext = senderFileName.pathExtension.lowercaseString;
  if (![allowed containsObject:ext]) ext = @"jpeg";
  NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  NSString *dir = [docs stringByAppendingPathComponent:@"ReceivedFiles"];
  [[NSFileManager defaultManager] createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
  NSString *name = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:ext];
  return [dir stringByAppendingPathComponent:name];
}

static void linphone_iphone_message_received(LinphoneCore *lc, LinphoneChatRoom *room, LinphoneChatMessage *message) {
    const LinphoneAddress *dbgPeer = linphone_chat_room_get_peer_address(room);
    NSString *dbgPeerUser = [NSString stringWithUTF8String:linphone_address_get_username(dbgPeer) ?: ""];
    NSLog(@"[LinphoneManager] message_received: from=%@", dbgPeerUser);

    // Skip IMDN delivery/read receipts — they are SIP control messages, not chat messages.
    // The server forwards them as MESSAGE with Content-Type: message/imdn+xml which Linphone
    // fires through message_received; without this guard they render as empty bubbles.
    const bctbx_list_t *earlyContents = linphone_chat_message_get_contents(message);
    for (const bctbx_list_t *eit = earlyContents; eit != NULL; eit = eit->next) {
        LinphoneContent *content = (LinphoneContent *)eit->data;
        const char *ctype    = linphone_content_get_type(content);
        const char *csubtype = linphone_content_get_subtype(content);
        if (ctype && csubtype &&
            strcmp(ctype, "message") == 0 && strcmp(csubtype, "imdn+xml") == 0) {
            NSLog(@"[LinphoneManager] message_received: skipping IMDN receipt");
            return;
        }
    }

    // Intercept X-CANS-CTRL camera-state control messages — convert to video state event,
    // never show in chat UI. Mirrors Android NativeModuleAndroid onMessageReceived guard.
    const char *ctrlHeader = linphone_chat_message_get_custom_header(message, "X-CANS-CTRL");
    if (ctrlHeader && strlen(ctrlHeader) > 0) {
        NSString *ctrlValue = [NSString stringWithUTF8String:ctrlHeader];
        NSLog(@"[LinphoneManager] message_received: X-CANS-CTRL=%@ → remote video state", ctrlValue);
        BOOL enabled = [ctrlValue isEqualToString:@"video-state:on"];
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:kLinphoneRemoteVideoStateUpdate
                              object:nil
                            userInfo:@{@"enabled": @(enabled)}];
        });
        linphone_chat_room_mark_as_read(room);
        return;
    }

    // id: X-Request-ID preferred, fallback to native messageId
    const char *requestIdC = linphone_chat_message_get_custom_header(message, "X-Request-ID");
    NSString *msgId;
    if (requestIdC && strlen(requestIdC) > 0) {
        msgId = [NSString stringWithUTF8String:requestIdC];
    } else {
        const char *nativeIdC = linphone_chat_message_get_message_id(message);
        msgId = (nativeIdC && strlen(nativeIdC) > 0)
            ? [NSString stringWithUTF8String:nativeIdC]
            : [NSString stringWithFormat:@"msg_%ld", (long)linphone_chat_message_get_time(message)];
    }

    NSString *text = lm_getMessageText(message);

    BOOL isImage          = NO;
    BOOL attachedDownloadCbs = NO;
    NSString *imagePath = @"";
    const bctbx_list_t *contents = linphone_chat_message_get_contents(message);
    for (const bctbx_list_t *cit = contents; cit != NULL; cit = cit->next) {
        LinphoneContent *content = (LinphoneContent *)cit->data;
        const char *ctype = linphone_content_get_type(content);
        if (ctype && strcmp(ctype, "image") == 0) {
            isImage = YES;
            const char *fp = linphone_content_get_file_path(content);
            if (fp && strlen(fp) > 0) {
                imagePath = [NSString stringWithFormat:@"file://%s", fp];
            }
            break;
        }
        // RCS file-transfer envelope (application/vnd.gsma.rcs-ft-http+xml) —
        // the actual file must be downloaded before we have a local path.
        if (linphone_content_is_file_transfer(content)) {
            isImage = YES;
            const char *existingPath = linphone_content_get_file_path(content);
            if (existingPath && strlen(existingPath) > 0) {
                imagePath = [NSString stringWithFormat:@"file://%s", existingPath];
            } else {
                // Set a local destination path so Linphone knows where to write the file.
                // The sender's file name is never part of the path: it could hold "../" or
                // name a file such as linphonerc_standalone in Documents, and two images with
                // the same name (or the same second) would overwrite each other.
                const char *nameC = linphone_content_get_name(content);
                NSString *localPath = LMReceivedFilePath(nameC ? @(nameC) : nil);
                linphone_content_set_file_path(content, localPath.UTF8String);

                // Attach per-message callbacks and start the download.
                // lm_incoming_img_state_changed handles both FileTransferDone and delivery
                // states for these messages — do not overwrite with lm_incoming_msg_state_changed.
                LinphoneChatMessageCbs *msgCbs = linphone_chat_message_get_callbacks(message);
                if (msgCbs) {
                    linphone_chat_message_cbs_set_msg_state_changed(msgCbs, lm_incoming_img_state_changed);
                    linphone_chat_message_cbs_set_file_transfer_progress_indication(msgCbs, lm_img_progress);
                    attachedDownloadCbs = YES;
                }
                linphone_chat_message_download_content(message, content);
                NSLog(@"[LinphoneManager] message_received: incoming image download started → %@", localPath);
            }
            break;
        }
    }
    if (!isImage && [text hasPrefix:@"<?xml"] && [text containsString:@"file-info"]) {
        isImage = YES;
        text = @"";
    }

    // Attach delivery-status monitor to incoming messages whose default Cbs slot is still free
    // (text messages and already-downloaded images). Mirrors Android monitorMessageStatus which
    // calls message.addListener(ChatMessageListenerStub) for every incoming message.
    // File-transfer images already have lm_incoming_img_state_changed on the Cbs slot —
    // that callback now also handles Delivered/DeliveredToUser/Displayed forwarding.
    if (!attachedDownloadCbs) {
        LinphoneChatMessageCbs *msgCbs = linphone_chat_message_get_callbacks(message);
        if (msgCbs) {
            linphone_chat_message_cbs_set_msg_state_changed(msgCbs, lm_incoming_msg_state_changed);
        }
    }

    // Never the text itself: it lands in the system log and in any sysdiagnose.
    NSLog(@"[LinphoneManager] message_received: len=%lu isImage=%d", (unsigned long)text.length, isImage);

    if (!isImage && [text length] == 0) {
        NSLog(@"[LinphoneManager] message_received: skipping empty-content message");
        return;
    }

    const LinphoneAddress *peerAddr = linphone_chat_room_get_peer_address(room);
    NSString *peerUri = [NSString stringWithUTF8String:linphone_address_as_string_uri_only(peerAddr) ?: ""];
    NSString *peerUser = [NSString stringWithUTF8String:linphone_address_get_username(peerAddr) ?: ""];

    NSDictionary *dict = @{
        @"id":        msgId,
        @"sender":    @"other",
        @"text":      isImage ? @"[Image]" : text,
        @"timestamp": @(linphone_chat_message_get_time(message) * 1000.0),
        @"peerUri":   peerUri,
        @"chatWith":  peerUser,
        @"type":      isImage ? @"image" : @"text",
        @"status":    @"Delivered",
        @"isRead":    @NO,
        @"imageUri":  imagePath,
    };

    [[NSNotificationCenter defaultCenter] postNotificationName:@"LinphoneMessageReceived" object:nil userInfo:dict];
}

// Per-message callback — Linphone 5.x per-message Cbs API.
// linphone_core_cbs_set_chat_message_state_changed does not exist on CoreCbs;
// this function is set individually on each outgoing message via linphone_chat_message_get_callbacks().
static void lm_chat_msg_state_changed(LinphoneChatMessage *msg, LinphoneChatMessageState state) {
    const char *requestIdC = linphone_chat_message_get_custom_header(msg, "X-Request-ID");
    NSString *msgId;
    if (requestIdC && strlen(requestIdC) > 0) {
        msgId = [NSString stringWithUTF8String:requestIdC];
    } else {
        const char *nativeIdC = linphone_chat_message_get_message_id(msg);
        if (nativeIdC && strlen(nativeIdC) > 0) {
            msgId = [NSString stringWithUTF8String:nativeIdC];
        } else {
            msgId = [NSString stringWithFormat:@"msg_%ld", (long)linphone_chat_message_get_time(msg)];
        }
    }

    BOOL isOutgoing = linphone_chat_message_is_outgoing(msg);
    LinphoneChatRoom *room = linphone_chat_message_get_chat_room(msg);
    const LinphoneAddress *peerAddr = linphone_chat_room_get_peer_address(room);
    NSString *chatWith = [NSString stringWithUTF8String:linphone_address_get_username(peerAddr) ?: ""];

    NSString *statusStr = lm_chatMessageStateToString(state);
    NSLog(@"[LinphoneManager] lm_chat_msg_state_changed: id=%@, status=%@, chatWith=%@", msgId, statusStr, chatWith);

    NSDictionary *dict = @{
        @"id":        msgId,
        @"status":    statusStr,
        @"sender":    isOutgoing ? @"me" : @"other",
        @"timestamp": @(linphone_chat_message_get_time(msg) * 1000.0),
        @"chatWith":  chatWith,
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"LinphoneMessageStateChanged" object:nil userInfo:dict];
    });
}

// Mirrors Android monitorMessageStatus — attaches a ChatMessageListenerStub to each
// received message so that Delivered / DeliveredToUser / Displayed state transitions
// are forwarded to JS as onMessageStatusChanged events (read-receipt / delivery icons).
// Deactivates itself on terminal states by nulling the callback pointer, which is the
// C equivalent of Android's msg.removeListener(this).
static void lm_incoming_msg_state_changed(LinphoneChatMessage *msg, LinphoneChatMessageState state) {
    const char *requestIdC = linphone_chat_message_get_custom_header(msg, "X-Request-ID");
    NSString *msgId;
    if (requestIdC && strlen(requestIdC) > 0) {
        msgId = [NSString stringWithUTF8String:requestIdC];
    } else {
        const char *nativeIdC = linphone_chat_message_get_message_id(msg);
        if (nativeIdC && strlen(nativeIdC) > 0) {
            msgId = [NSString stringWithUTF8String:nativeIdC];
        } else {
            msgId = [NSString stringWithFormat:@"msg_%ld", (long)linphone_chat_message_get_time(msg)];
        }
    }

    LinphoneChatRoom *room     = linphone_chat_message_get_chat_room(msg);
    const LinphoneAddress *peer = linphone_chat_room_get_peer_address(room);
    NSString *chatWith = [NSString stringWithUTF8String:linphone_address_get_username(peer) ?: ""];

    NSString *statusStr = lm_chatMessageStateToString(state);
    NSLog(@"[LinphoneManager] lm_incoming_msg_state_changed: id=%@, status=%@, chatWith=%@",
          msgId, statusStr, chatWith);

    NSDictionary *dict = @{
        @"id":        msgId,
        @"status":    statusStr,
        @"sender":    @"other",
        @"timestamp": @(linphone_chat_message_get_time(msg) * 1000.0),
        @"chatWith":  chatWith,
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"LinphoneMessageStateChanged"
                          object:nil
                        userInfo:dict];
    });

    // Deactivate on terminal states — mirrors Android msg.removeListener(this).
    // Setting the pointer to NULL stops further firings; the Cbs object is owned
    // by the message and will be freed when the message is released.
    BOOL isTerminal = (state == LinphoneChatMessageStateDisplayed      ||
                       state == LinphoneChatMessageStateNotDelivered    ||
                       state == LinphoneChatMessageStateFileTransferError);
    if (isTerminal) {
        LinphoneChatMessageCbs *cbs = linphone_chat_message_get_callbacks(msg);
        if (cbs) {
            linphone_chat_message_cbs_set_msg_state_changed(cbs, NULL);
        }
    }
}

// Image message state-change callback — emits full content (including imageUri) via
// "LinphoneMessageReceived" so the JS onMessageReceived handler can update imageUri.
static void lm_img_msg_state_changed(LinphoneChatMessage *msg, LinphoneChatMessageState state) {
    const char *requestIdC = linphone_chat_message_get_custom_header(msg, "X-Request-ID");
    NSString *msgId;
    if (requestIdC && strlen(requestIdC) > 0) {
        msgId = [NSString stringWithUTF8String:requestIdC];
    } else {
        const char *nativeIdC = linphone_chat_message_get_message_id(msg);
        if (nativeIdC && strlen(nativeIdC) > 0) {
            msgId = [NSString stringWithUTF8String:nativeIdC];
        } else {
            msgId = [NSString stringWithFormat:@"msg_%ld", (long)linphone_chat_message_get_time(msg)];
        }
    }

    LinphoneChatRoom *room = linphone_chat_message_get_chat_room(msg);
    const LinphoneAddress *peerAddr = linphone_chat_room_get_peer_address(room);
    NSString *chatWith = [NSString stringWithUTF8String:linphone_address_get_username(peerAddr) ?: ""];
    NSString *peerUri  = [NSString stringWithUTF8String:linphone_address_as_string_uri_only(peerAddr) ?: ""];

    NSString *imagePath = @"";
    const bctbx_list_t *contents = linphone_chat_message_get_contents(msg);
    for (const bctbx_list_t *cit = contents; cit != NULL; cit = cit->next) {
        LinphoneContent *content = (LinphoneContent *)cit->data;
        const char *ctype = linphone_content_get_type(content);
        if (ctype && strcmp(ctype, "image") == 0) {
            const char *fp = linphone_content_get_file_path(content);
            if (fp && strlen(fp) > 0) {
                imagePath = [NSString stringWithFormat:@"file://%s", fp];
            }
            break;
        }
    }

    BOOL isOutgoing = linphone_chat_message_is_outgoing(msg);
    NSString *statusStr = lm_chatMessageStateToString(state);
    NSLog(@"[LinphoneManager] lm_img_msg_state_changed: id=%@, status=%@, chatWith=%@", msgId, statusStr, chatWith);

    // Clean up stall-detection tracking on any terminal state.
    BOOL isTerminal = (state == LinphoneChatMessageStateDelivered ||
                       state == LinphoneChatMessageStateNotDelivered ||
                       state == LinphoneChatMessageStateFileTransferError ||
                       state == LinphoneChatMessageStateFileTransferDone ||
                       state == LinphoneChatMessageStateDisplayed);
    if (isTerminal && requestIdC && strlen(requestIdC) > 0) {
        NSString *reqIdCleanup = [NSString stringWithUTF8String:requestIdC];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (lm_timerGens)   [lm_timerGens   removeObjectForKey:reqIdCleanup];
            if (lm_lastOffsets) [lm_lastOffsets  removeObjectForKey:reqIdCleanup];
        });
    }

    NSDictionary *dict = @{
        @"id":        msgId,
        @"status":    statusStr,
        @"sender":    isOutgoing ? @"me" : @"other",
        @"timestamp": @(linphone_chat_message_get_time(msg) * 1000.0),
        @"chatWith":  chatWith,
        @"peerUri":   peerUri,
        @"type":      @"image",
        @"text":      @"[Image]",
        @"imageUri":  imagePath,
        @"isRead":    @YES,
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"LinphoneMessageReceived" object:nil userInfo:dict];
    });
}

// Per-message state callback for INCOMING file-transfer downloads.
// Posts LinphoneMessageContentUpdated when the file is fully downloaded so JS can
// replace the placeholder image bubble with the real local URI.
static void lm_incoming_img_state_changed(LinphoneChatMessage *msg, LinphoneChatMessageState state) {
    // Forward delivery states (Delivered / DeliveredToUser / Displayed) to JS so that
    // read-receipt and delivery icons update for file-transfer image messages, matching
    // Android's monitorMessageStatus which attaches one listener to every received message.
    if (state == LinphoneChatMessageStateDelivered       ||
        state == LinphoneChatMessageStateDeliveredToUser ||
        state == LinphoneChatMessageStateDisplayed) {

        const char *reqC = linphone_chat_message_get_custom_header(msg, "X-Request-ID");
        NSString *delivId;
        if (reqC && strlen(reqC) > 0) {
            delivId = [NSString stringWithUTF8String:reqC];
        } else {
            const char *nativeC = linphone_chat_message_get_message_id(msg);
            delivId = (nativeC && strlen(nativeC) > 0)
                ? [NSString stringWithUTF8String:nativeC]
                : [NSString stringWithFormat:@"msg_%ld", (long)linphone_chat_message_get_time(msg)];
        }
        LinphoneChatRoom *delivRoom    = linphone_chat_message_get_chat_room(msg);
        const LinphoneAddress *delivPeer = linphone_chat_room_get_peer_address(delivRoom);
        NSString *delivWith = [NSString stringWithUTF8String:linphone_address_get_username(delivPeer) ?: ""];
        NSString *delivStatus = lm_chatMessageStateToString(state);
        NSLog(@"[LinphoneManager] lm_incoming_img_state_changed: delivery id=%@ status=%@", delivId, delivStatus);

        NSDictionary *delivDict = @{
            @"id":        delivId,
            @"status":    delivStatus,
            @"sender":    @"other",
            @"timestamp": @(linphone_chat_message_get_time(msg) * 1000.0),
            @"chatWith":  delivWith,
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"LinphoneMessageStateChanged"
                              object:nil
                            userInfo:delivDict];
        });

        // Deactivate on Displayed (terminal) — keep alive through Delivered/DeliveredToUser
        // so FileTransferDone processing below can still run if it fires after Displayed.
        if (state == LinphoneChatMessageStateDisplayed) {
            LinphoneChatMessageCbs *cbs = linphone_chat_message_get_callbacks(msg);
            if (cbs) {
                linphone_chat_message_cbs_set_msg_state_changed(cbs, NULL);
            }
        }
        return;
    }

    if (state == LinphoneChatMessageStateFileTransferError ||
        state == LinphoneChatMessageStateNotDelivered) {
        NSLog(@"[LinphoneManager] lm_incoming_img_state_changed: download FAILED state=%d "
              @"(check disk space — ENOSPC causes silent failure)", (int)state);
        return;
    }
    if (state != LinphoneChatMessageStateFileTransferDone) return;

    const char *requestIdC = linphone_chat_message_get_custom_header(msg, "X-Request-ID");
    NSString *msgId;
    if (requestIdC && strlen(requestIdC) > 0) {
        msgId = [NSString stringWithUTF8String:requestIdC];
    } else {
        const char *nativeIdC = linphone_chat_message_get_message_id(msg);
        if (nativeIdC && strlen(nativeIdC) > 0) {
            msgId = [NSString stringWithUTF8String:nativeIdC];
        } else {
            msgId = [NSString stringWithFormat:@"msg_%ld", (long)linphone_chat_message_get_time(msg)];
        }
    }

    LinphoneChatRoom *room = linphone_chat_message_get_chat_room(msg);
    const LinphoneAddress *peerAddr = linphone_chat_room_get_peer_address(room);
    NSString *chatWith = [NSString stringWithUTF8String:linphone_address_get_username(peerAddr) ?: ""];
    NSString *peerUri  = [NSString stringWithUTF8String:linphone_address_as_string_uri_only(peerAddr) ?: ""];

    // Find the downloaded file path from whichever content has one.
    NSString *imagePath = @"";
    const bctbx_list_t *contents = linphone_chat_message_get_contents(msg);
    for (const bctbx_list_t *cit = contents; cit != NULL; cit = cit->next) {
        LinphoneContent *content = (LinphoneContent *)cit->data;
        const char *fp = linphone_content_get_file_path(content);
        if (fp && strlen(fp) > 0) {
            imagePath = [NSString stringWithFormat:@"file://%s", fp];
            break;
        }
    }

    NSLog(@"[LinphoneManager] lm_incoming_img_state_changed: id=%@, chatWith=%@, path=%@",
          msgId, chatWith, imagePath);

    NSDictionary *dict = @{
        @"id":        msgId,
        @"chatWith":  chatWith,
        @"peerUri":   peerUri,
        @"imageUri":  imagePath,
        @"type":      @"image",
        @"text":      @"[Image]",
        @"status":    @"Delivered",
        @"sender":    @"other",
        @"isRead":    @NO,
        @"timestamp": @(linphone_chat_message_get_time(msg) * 1000.0),
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:@"LinphoneMessageContentUpdated"
                          object:nil
                        userInfo:dict];
    });
}

// ── Transfer stall detection ──────────────────────────────────────────────
// Mirrors Android NativeModuleAndroid.startTransferTimeout.
static NSMutableDictionary *lm_timerGens   = nil; // requestId → @(generation)
static NSMutableDictionary *lm_lastOffsets = nil; // requestId → @(lastOffset)

static void lm_startTransferTimeout(LinphoneChatMessage *msg, NSString *reqId, size_t currentOffset) {
    if (!lm_timerGens)   lm_timerGens   = [NSMutableDictionary dictionary];
    if (!lm_lastOffsets) lm_lastOffsets  = [NSMutableDictionary dictionary];

    NSInteger newGen = [lm_timerGens[reqId] integerValue] + 1;
    lm_timerGens[reqId] = @(newGen);
    NSInteger capturedGen = newGen;
    NSInteger capturedOff = (NSInteger)currentOffset;

    if (!lm_lastOffsets[reqId]) {
        lm_lastOffsets[reqId] = @(-1);
    }

    // Retain message so the pointer stays valid when the block fires 15 s later.
    linphone_chat_message_ref(msg);
    LinphoneChatMessage *capturedMsg = msg;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // Superseded by a newer timer — nothing to do.
        if ([lm_timerGens[reqId] integerValue] != capturedGen) {
            linphone_chat_message_unref(capturedMsg);
            return;
        }

        NSInteger lastOff = [lm_lastOffsets[reqId] integerValue];
        LinphoneChatMessageState state = linphone_chat_message_get_state(capturedMsg);
        BOOL stalled = (state == LinphoneChatMessageStateFileTransferInProgress)
                       && (capturedOff <= lastOff);

        if (stalled) {
            NSLog(@"[LinphoneManager] lm_startTransferTimeout: stall detected for %@ — cancelling", reqId);
            linphone_chat_message_cancel_file_transfer(capturedMsg);

            LinphoneChatRoom *room = linphone_chat_message_get_chat_room(capturedMsg);
            const LinphoneAddress *peer = linphone_chat_room_get_peer_address(room);
            NSString *chatWith = [NSString stringWithUTF8String:linphone_address_get_username(peer) ?: ""];
            NSString *peerUri  = [NSString stringWithUTF8String:linphone_address_as_string_uri_only(peer) ?: ""];
            NSDictionary *errDict = @{
                @"id":        reqId,
                @"status":    @"FileTransferError",
                @"type":      @"image",
                @"text":      @"[Image]",
                @"imageUri":  @"",
                @"chatWith":  chatWith,
                @"peerUri":   peerUri,
                @"sender":    @"me",
                @"isRead":    @YES,
                @"timestamp": @(linphone_chat_message_get_time(capturedMsg) * 1000.0),
            };
            // Post to LinphoneMessageReceived (mirrors Android emitting onMessageReceived
            // from startTransferTimeout) so the chat bubble updates via onMessageReceived.
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"LinphoneMessageReceived"
                              object:nil
                            userInfo:errDict];
            [lm_timerGens   removeObjectForKey:reqId];
            [lm_lastOffsets  removeObjectForKey:reqId];
        } else {
            // Progress was made — record this offset for the next timer check.
            lm_lastOffsets[reqId] = @(capturedOff);
            [lm_timerGens   removeObjectForKey:reqId];
        }
        linphone_chat_message_unref(capturedMsg);
    });
}

// File transfer progress callback — fires for both upload and download.
static void lm_img_progress(LinphoneChatMessage *msg, LinphoneContent *content, size_t offset, size_t total) {
    const char *requestIdC = linphone_chat_message_get_custom_header(msg, "X-Request-ID");
    NSString *msgId;
    if (requestIdC && strlen(requestIdC) > 0) {
        msgId = [NSString stringWithUTF8String:requestIdC];
    } else {
        const char *nativeIdC = linphone_chat_message_get_message_id(msg);
        msgId = (nativeIdC && strlen(nativeIdC) > 0)
            ? [NSString stringWithUTF8String:nativeIdC]
            : [NSString stringWithFormat:@"msg_%ld", (long)linphone_chat_message_get_time(msg)];
    }

    int percent = (total > 0) ? (int)((offset * 100) / total) : 0;

    LinphoneChatRoom *room = linphone_chat_message_get_chat_room(msg);
    const LinphoneAddress *peerAddr = linphone_chat_room_get_peer_address(room);
    NSString *chatWith = [NSString stringWithUTF8String:linphone_address_get_username(peerAddr) ?: ""];

    NSDictionary *dict = @{
        @"id":       msgId,
        @"progress": @(percent),
        @"status":   @"FileTransferInProgress",
        @"chatWith": chatWith,
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"LinphoneMessageProgress" object:nil userInfo:dict];
        // Start stall-detection timer for outgoing uploads only.
        if (linphone_chat_message_is_outgoing(msg) && requestIdC && strlen(requestIdC) > 0) {
            NSString *reqId = [NSString stringWithUTF8String:requestIdC];
            lm_startTransferTimeout(msg, reqId, offset);
        }
    });
}

static void linphone_iphone_info_received(LinphoneCore *lc, LinphoneCall *call, const LinphoneInfoMessage *msg) {
    const LinphoneContent *content = linphone_info_message_get_content(msg);
    if (!content) return;

    const char *type = linphone_content_get_type(content);
    const char *subtype = linphone_content_get_subtype(content);

    if (type && subtype &&
        strcmp(type, "application") == 0 &&
        strcmp(subtype, "cans-video-state") == 0) {

        const char *body = linphone_content_get_utf8_text(content);
        BOOL enabled = body && strcmp(body, "video=on") == 0;

        NSLog(@"[LinphoneManager] SIP INFO cans-video-state received: %s", body ?: "(null)");

        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter]
                postNotificationName:kLinphoneRemoteVideoStateUpdate
                              object:nil
                            userInfo:@{@"enabled": @(enabled)}];
        });
    }
}

// ── Push Notification ────────────────────────────────────────────────────

+ (BOOL)isCallKitEnabled {
#if !TARGET_OS_SIMULATOR
    return theLinphoneCore
        ? linphone_config_get_int(linphone_core_get_config(theLinphoneCore), "app", "use_callkit", 0) == 1
        : NO;
#else
    return NO;
#endif
}

- (void)injectVoIPToken:(NSString *)voipToken
             forAccount:(LinphoneAccount *)account
      completionHandler:(void (^)(BOOL))completion {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!theLinphoneCore || !voipToken.length) {
      if (completion) completion(NO);
      return;
    }
    LinphoneAccount *targetAcc = account ?: linphone_core_get_default_account(theLinphoneCore);
    if (!targetAcc) {
      NSLog(@"[LinphoneManager] injectVoIPToken: no account available");
      if (completion) completion(NO);
      return;
    }

    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    LinphoneAccountParams *params =
        linphone_account_params_clone(linphone_account_get_params(targetAcc));

    // Strip existing pn-* params, keep everything else (e.g. app-login-type=cans)
    const char *existing = linphone_account_params_get_contact_uri_parameters(params);
    NSString *existingStr = existing ? [NSString stringWithUTF8String:existing] : @"";
    NSMutableArray *cleanParts = [NSMutableArray array];
    for (NSString *part in [existingStr componentsSeparatedByString:@";"]) {
      if (part.length > 0 && ![part hasPrefix:@"pn-"]) {
        [cleanParts addObject:part];
      }
    }
    NSString *prefix = cleanParts.count > 0
        ? [[cleanParts componentsJoinedByString:@";"] stringByAppendingString:@";"]
        : @"";

    // pn-param format: {teamId}.{voipBundleId}.{services}
    // pn-prid format:  {token}:voip  (voip-only until remote-notification token is plumbed through)
    // DEBUG sends to sandbox push client (.voip.dev); Release sends to production (.voip).
    NSString *teamId = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CansAPNSTeamId"] ?: @"N27H9XFR3R";
    NSString *services = @"voip";
    NSString *voipBundleId = bundleId;
    NSString *pnPrid = voipToken;
#if DEBUG
    NSString *pnProvider = @"apns.dev";
#else
    NSString *pnProvider = @"apns";
#endif
    NSString *fullParams = [NSString stringWithFormat:
        @"%@pn-provider=%@;pn-param=%@.%@.%@;pn-prid=%@;pn-timeout=0",
        prefix, pnProvider, teamId, voipBundleId, services, pnPrid];

    linphone_account_params_set_contact_uri_parameters(params, fullParams.UTF8String);
    linphone_account_params_set_push_notification_allowed(params, NO);
    linphone_account_set_params(targetAcc, params);
    linphone_account_params_unref(params);
    linphone_core_refresh_registers(theLinphoneCore);

    NSLog(@"[LinphoneManager] VoIP token injected — pn-param=%@.%@.%@", teamId, voipBundleId, services);
    if (completion) completion(YES);
  });
}

// ROLLED BACK : Converted to a no-op stub so the APNs token call site keeps working without modifying account registration. _lastRemoteAPNsToken is preserved for potential future use.
- (void)injectRemoteAPNsToken:(NSString *)remoteToken
                   forAccount:(LinphoneAccount *)account
            completionHandler:(void (^)(BOOL))completion {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!remoteToken.length) {
      if (completion) completion(NO);
      return;
    }
    _lastRemoteAPNsToken = remoteToken;
    NSLog(@"[LinphoneManager] injectRemoteAPNsToken: rolled back — not applying (see comment above injectVoIPToken:)");
    if (completion) completion(YES);
  });
}

- (void)injectFCMToken:(NSString *)fcmToken
            forAccount:(LinphoneAccount *)account
     completionHandler:(void (^)(BOOL))completion {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!theLinphoneCore || !fcmToken.length) {
      if (completion) completion(NO);
      return;
    }
    LinphoneAccount *targetAcc = account ?: linphone_core_get_default_account(theLinphoneCore);
    if (!targetAcc) {
      NSLog(@"[LinphoneManager] injectFCMToken: no account available");
      if (completion) completion(NO);
      return;
    }

    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    LinphoneAccountParams *params =
        linphone_account_params_clone(linphone_account_get_params(targetAcc));

    const char *existing = linphone_account_params_get_contact_uri_parameters(params);
    NSString *existingStr = existing ? [NSString stringWithUTF8String:existing] : @"";

    // VoIP APNs must remain the active push channel — it is the only mechanism that can
    // wake a force-killed app. If it is already set, skip FCM overwrite entirely.
    if ([existingStr containsString:@"pn-provider=apns"]) {
      NSLog(@"[LinphoneManager] injectFCMToken: VoIP APNs already registered — skipping FCM overwrite");
      linphone_account_params_unref(params);
      if (completion) completion(NO);
      return;
    }

    // Strip existing pn-* params, keep everything else (e.g. app-login-type=cans)
    NSMutableArray *cleanParts = [NSMutableArray array];
    for (NSString *part in [existingStr componentsSeparatedByString:@";"]) {
      if (part.length > 0 && ![part hasPrefix:@"pn-"]) {
        [cleanParts addObject:part];
      }
    }
    NSString *prefix = cleanParts.count > 0
        ? [[cleanParts componentsJoinedByString:@";"] stringByAppendingString:@";"]
        : @"";

    // Percent-encode the FCM token so ':' (and other SIP-special chars) don't cause
    // the Linphone SIP stack to wrap the value in SIP double-quotes.  When quoted,
    // FreeSWITCH passes the literal '"token"' string to FCM → delivery fails.
    NSCharacterSet *sipTokenChars = [NSCharacterSet
        characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"];
    NSString *encodedToken = [fcmToken
        stringByAddingPercentEncodingWithAllowedCharacters:sipTokenChars] ?: fcmToken;
    // pn-timeout=60: gives FreeSWITCH 60 s to wait for re-registration after push wake-up.
    NSString *fullParams = [NSString stringWithFormat:
        @"%@pn-provider=fcm;pn-param=%@;pn-prid=%@;pn-timeout=60",
        prefix, bundleId, encodedToken];

    linphone_account_params_set_contact_uri_parameters(params, fullParams.UTF8String);
    linphone_account_params_set_push_notification_allowed(params, NO); // disable built-in push
    linphone_account_set_params(targetAcc, params);
    linphone_account_params_unref(params);
    linphone_core_refresh_registers(theLinphoneCore);

    NSLog(@"[LinphoneManager] FCM token injected (pn-param=%@)", bundleId);
    if (completion) completion(YES);
  });
}

- (void)removeFCMTokenForAccount:(LinphoneAccount *)account {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!theLinphoneCore) return;
    LinphoneAccount *targetAcc = account ?: linphone_core_get_default_account(theLinphoneCore);
    if (!targetAcc) return;

    LinphoneAccountParams *params =
        linphone_account_params_clone(linphone_account_get_params(targetAcc));
    const char *existing = linphone_account_params_get_contact_uri_parameters(params);
    NSString *existingStr = existing ? [NSString stringWithUTF8String:existing] : @"";
    NSMutableArray *cleanParts = [NSMutableArray array];
    for (NSString *part in [existingStr componentsSeparatedByString:@";"]) {
      if (part.length > 0 && ![part hasPrefix:@"pn-"]) {
        [cleanParts addObject:part];
      }
    }
    NSString *cleanParams = [cleanParts componentsJoinedByString:@";"];
    linphone_account_params_set_contact_uri_parameters(params, cleanParams.UTF8String);
    linphone_account_set_params(targetAcc, params);
    linphone_account_params_unref(params);
    linphone_core_refresh_registers(theLinphoneCore);
    NSLog(@"[LinphoneManager] FCM pn-* params removed from contact URI");
  });
}

- (void)processPushNotification:(NSString *)callId {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!theLinphoneCore) return;
    if (callId.length > 0) {
      // If there are active calls and none matches this callId, the push arrived late
      // for a call already busy-declined/ended. Calling linphone_core_process_push_notification
      // with a stale callId can terminate the active session — skip it.
      const bctbx_list_t *calls = linphone_core_get_calls(theLinphoneCore);
      if (calls != NULL) {
        BOOL matched = NO;
        for (const bctbx_list_t *it = calls; it; it = it->next) {
          LinphoneCall *c = (LinphoneCall *)it->data;
          const LinphoneCallLog *log = linphone_call_get_call_log(c);
          const char *cid = log ? linphone_call_log_get_call_id(log) : NULL;
          if (cid && [callId isEqualToString:[NSString stringWithUTF8String:cid]]) {
            matched = YES;
            break;
          }
        }
        if (!matched) {
          return;
        }
      }
      linphone_core_process_push_notification(theLinphoneCore, callId.UTF8String);
    } else {
      linphone_core_refresh_registers(theLinphoneCore);
    }
  });
}

- (BOOL)getPushNotification {
    if (!theLinphoneCore) return NO;
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (!acc) return NO;
    const char *cp = linphone_account_params_get_contact_uri_parameters(
        linphone_account_get_params(acc));
    NSString *cpStr = cp ? [NSString stringWithUTF8String:cp] : @"";
    return [cpStr containsString:@"pn-provider"];
}

- (int)getExpires {
    if (!theLinphoneCore) return 3600;
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        return linphone_account_params_get_expires(linphone_account_get_params(acc));
    }
    return 3600;
}

- (void)setExpire:(int)seconds {
    if (!theLinphoneCore) return;
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (!acc) return;
    LinphoneAccountParams *params = linphone_account_params_clone(linphone_account_get_params(acc));
    linphone_account_params_set_expires(params, seconds);
    linphone_account_set_params(acc, params);
    linphone_account_params_unref(params);
    NSLog(@"[LinphoneManager] setExpire: %d seconds", seconds);
}

- (NSString *)getPrefix {
    if (!theLinphoneCore) return @"";
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        const char *prefix = linphone_account_params_get_international_prefix(linphone_account_get_params(acc));
        return prefix ? [NSString stringWithUTF8String:prefix] : @"";
    }
    return @"";
}

- (BOOL)getReplaceBy00 {
    return NO;
}

- (NSString *)getUsername {
    if (!theLinphoneCore) return @"";
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        const LinphoneAddress *addr = linphone_account_params_get_identity_address(linphone_account_get_params(acc));
        const char *user = linphone_address_get_username(addr);
        return user ? [NSString stringWithUTF8String:user] : @"";
    }
    return @"";
}

- (NSString *)getPassword {
    if (!theLinphoneCore) return @"";
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        const LinphoneAccountParams *params = linphone_account_get_params(acc);
        const LinphoneAddress *identity = linphone_account_params_get_identity_address(params);
        if (identity) {
            const char *username = linphone_address_get_username(identity);
            const char *domain = linphone_address_get_domain(identity);
            const LinphoneAuthInfo *authInfo = linphone_core_find_auth_info(theLinphoneCore, NULL, username, domain);
            if (authInfo) {
                const char *pw = linphone_auth_info_get_password(authInfo);
                return pw ? [NSString stringWithUTF8String:pw] : @"";
            }
        }
    }
    return @"";
}

- (NSString *)getDisplayName {
    if (!theLinphoneCore) return @"";
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        const LinphoneAddress *addr = linphone_account_params_get_identity_address(linphone_account_get_params(acc));
        const char *display_name = linphone_address_get_display_name(addr);
        return display_name ? [NSString stringWithUTF8String:display_name] : @"";
    }
    return @"";
}

- (NSString *)getDomain {
    if (!theLinphoneCore) return @"";
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        const LinphoneAddress *addr = linphone_account_params_get_identity_address(linphone_account_get_params(acc));
        const char *domain = linphone_address_get_domain(addr);
        return domain ? [NSString stringWithUTF8String:domain] : @"";
    }
    return @"";
}

- (NSString *)getSipProxy {
    if (!theLinphoneCore) return @"";
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        const LinphoneAddress *server = linphone_account_params_get_server_address(linphone_account_get_params(acc));
        char *addr = server ? linphone_address_as_string(server) : NULL;
        NSString *proxy = addr ? [NSString stringWithUTF8String:addr] : @"";
        if (addr) ms_free(addr);
        return proxy;
    }
    return @"";
}

- (BOOL)getOutboundProxy {
    if (!theLinphoneCore) return NO;
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        return linphone_account_params_outbound_proxy_enabled(linphone_account_get_params(acc));
    }
    return NO;
}

- (NSString *)getStunServer {
    if (!theLinphoneCore) return @"";
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        LinphoneNatPolicy *policy = linphone_account_params_get_nat_policy(linphone_account_get_params(acc));
        const char *stun = policy ? linphone_nat_policy_get_stun_server(policy) : NULL;
        return stun ? [NSString stringWithUTF8String:stun] : @"";
    }
    return @"";
}

- (BOOL)getEnableICE {
    if (!theLinphoneCore) return NO;
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        LinphoneNatPolicy *policy = linphone_account_params_get_nat_policy(linphone_account_get_params(acc));
        return policy ? linphone_nat_policy_ice_enabled(policy) : NO;
    }
    return NO;
}

- (int)getAVPF {
    if (!theLinphoneCore) return 0;
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        return (int)linphone_account_params_get_avpf_mode(linphone_account_get_params(acc));
    }
    return 0;
}

- (int)getAvpfRrInterval {
    if (!theLinphoneCore) return 5;
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        return (int)linphone_account_params_get_avpf_rr_interval(linphone_account_get_params(acc));
    }
    return 5;
}

- (NSString *)getTransport {
    if (!theLinphoneCore) return @"udp";
    LinphoneAccount *acc = linphone_core_get_default_account(theLinphoneCore);
    if (acc) {
        LinphoneTransportType t = linphone_account_params_get_transport(linphone_account_get_params(acc));
        switch (t) {
            case LinphoneTransportUdp: return @"udp";
            case LinphoneTransportTcp: return @"tcp";
            case LinphoneTransportTls: return @"tls";
            case LinphoneTransportDtls: return @"dtls";
            default: return @"udp";
        }
    }
    return @"udp";
}

/// `app-login-type` from an account's contact URI parameters, or @"" when absent.
static NSString *CANSLoginTypeOfParams(const LinphoneAccountParams *params) {
  const char *cp = params ? linphone_account_params_get_contact_uri_parameters(params) : NULL;
  if (!cp) return @"";
  for (NSString *part in [[NSString stringWithUTF8String:cp] componentsSeparatedByString:@";"]) {
    NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([trimmed hasPrefix:@"app-login-type="]) {
      return [trimmed substringFromIndex:@"app-login-type=".length];
    }
  }
  return @"";
}

- (BOOL)checkSessionCansLogin {
  return NO;
}

static NSString *const kCANSSessionValid = @"VALID";
static NSString *const kCANSSessionExpired = @"EXPIRED";
static NSString *const kCANSSessionNone = @"NO_SESSION";

- (void)checkSessionCansLoginWithCompletion:(void (^)(NSString *status))completion {
  void (^finish)(NSString *) = ^(NSString *status) {
    NSLog(@"[CansConnect] checkSessionCansLogin: %@", status);
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(status); });
  };

  // Linphone objects are read on the main queue only.
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!theLinphoneCore) { finish(kCANSSessionNone); return; }
    const bctbx_list_t *accounts = linphone_core_get_account_list(theLinphoneCore);
    if (!accounts) { finish(kCANSSessionNone); return; }

    LinphoneAccount *account = linphone_core_get_default_account(theLinphoneCore);
    if (!account) account = (LinphoneAccount *)accounts->data;
    const LinphoneAccountParams *params = account ? linphone_account_get_params(account) : NULL;

    // Only a CANS login has a session (Android: loginType != ACCOUNT -> NO_SESSION). An account
    // with no tag is a raw-SIP login from before SIP accounts were tagged: CANS logins carry
    // `app-login-type=cans` since 1.0.15.
    NSString *loginType = CANSLoginTypeOfParams(params);
    if (![loginType isEqualToString:@"cans"]) {
      NSLog(@"[CansConnect] checkSessionCansLogin: login type '%@' is not cans", loginType);
      finish(kCANSSessionNone);
      return;
    }
    const LinphoneAddress *identity = params ? linphone_account_params_get_identity_address(params) : NULL;
    const char *u = identity ? linphone_address_get_username(identity) : NULL;
    const char *d = identity ? linphone_address_get_domain(identity) : NULL;
    if (!u || !d || strlen(u) == 0 || strlen(d) == 0) { finish(kCANSSessionNone); return; }

    NSString *username = [NSString stringWithUTF8String:u];
    NSString *identityAddress = [NSString stringWithFormat:@"%@@%@", username, [NSString stringWithUTF8String:d]];

    // The token is stored under the sign-in address, which can differ from the identity (see
    // CANSSignInUserStore). Then the identity itself, then the server domain, like Android.
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSString *signInAddress = [[[CANSSignInUserStore alloc] initWithDefaults:[NSUserDefaults standardUserDefaults]]
        signInAddressForIdentityAddress:identityAddress];
    if (signInAddress) [keys addObject:signInAddress];
    [keys addObject:identityAddress];
    const LinphoneAddress *server = linphone_account_params_get_server_address(params);
    const char *sd = server ? linphone_address_get_domain(server) : NULL;
    if (sd && strlen(sd) > 0) {
      [keys addObject:[NSString stringWithFormat:@"%@@%@", username, [NSString stringWithUTF8String:sd]]];
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *token = nil;
    NSString *domainId = nil;
    NSString *apiURL = nil;
    for (NSString *key in keys) {
      token = [defaults stringForKey:[NSString stringWithFormat:@"com.canscloud.accessToken.%@", key]];
      domainId = [defaults stringForKey:[NSString stringWithFormat:@"com.canscloud.domainUUID.%@", key]];
      apiURL = [defaults stringForKey:[kCANSApiLoginURLKeyPrefix stringByAppendingString:key]];
      if (token.length > 0) break;
    }
    if (token.length == 0 || domainId.length == 0) { finish(kCANSSessionExpired); return; }

    // An account signed in before the per-account key existed has only the global one.
    if (apiURL.length == 0) apiURL = [defaults stringForKey:kCANSApiLoginURL] ?: @"";
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@api/v3/%@/sip-credentials", apiURL, domainId]];
    if (apiURL.length == 0 || !url) { finish(kCANSSessionValid); return; }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"GET";
    req.timeoutInterval = 15;
    [req setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
    [[NSURLSession.sharedSession dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
          if (error || ![response isKindOfClass:[NSHTTPURLResponse class]]) {
            finish(kCANSSessionValid);
            return;
          }
          NSInteger code = ((NSHTTPURLResponse *)response).statusCode;
          finish(code == 401 || code == 403 ? kCANSSessionExpired : kCANSSessionValid);
        }] resume];
  });
}

// PATCH {apiURL}api/v3/{domainId}/user/{userId}/password-set
// Called after a PASSWORD_RESET_REQUIRED flow (CreatePasswordScreen).
- (void)forceSetPasswordWithDomainId:(NSString *)domainId
                              userId:(NSString *)userId
                               token:(NSString *)token
                         newPassword:(NSString *)newPassword
                          completion:(void (^)(BOOL success, NSString *error))completion {
  NSString *apiURL = [[NSUserDefaults standardUserDefaults] stringForKey:kCANSApiLoginURL] ?: @"";
  if (!apiURL.length) {
    NSLog(@"[LinphoneManager] forceSetPasswordWithDomainId: apiLoginURL missing");
    if (completion) completion(NO, @"API URL missing — please login again");
    return;
  }

  NSString *urlStr = [NSString stringWithFormat:@"%@api/v3/%@/user/%@/password-set", apiURL, domainId, userId];
  NSURL *url = [NSURL URLWithString:urlStr];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
  req.HTTPMethod = @"PATCH";
  [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  [req setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
  req.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"password" : newPassword} options:0 error:nil];

  [[NSURLSession.sharedSession dataTaskWithRequest:req
      completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
          NSLog(@"[LinphoneManager] forceSetPassword network error: %@", error);
          if (completion) completion(NO, error.localizedDescription);
          return;
        }
        NSHTTPURLResponse *httpResp = (NSHTTPURLResponse *)response;
        if (httpResp.statusCode >= 200 && httpResp.statusCode < 300) {
          NSLog(@"[LinphoneManager] forceSetPassword success: code=%ld", (long)httpResp.statusCode);
          if (completion) completion(YES, nil);
        } else {
          NSString *msg = [NSString stringWithFormat:@"Set password failed: %ld", (long)httpResp.statusCode];
          NSLog(@"[LinphoneManager] %@", msg);
          if (completion) completion(NO, msg);
        }
      }] resume];
}

- (void)schedulePausedByRemoteWatchdog:(LinphoneCall *)call {
    [self cancelPausedByRemoteWatchdog];
    _pausedByRemoteCall = call;
    __weak LinphoneManager *weakSelf = self;
    dispatch_block_t block = dispatch_block_create(0, ^{
        LinphoneManager *s = weakSelf;
        if (!s || !theLinphoneCore || !s->_pausedByRemoteCall) return;
        LinphoneCallState st = linphone_call_get_state(s->_pausedByRemoteCall);
        if (st == LinphoneCallPausedByRemote) {
            linphone_call_terminate(s->_pausedByRemoteCall);
        }
        s->_pausedByRemoteCall = NULL;
        s->_pausedByRemoteWatchdog = NULL;
    });
    _pausedByRemoteWatchdog = block;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), block);
}

- (void)cancelPausedByRemoteWatchdog {
    if (_pausedByRemoteWatchdog) {
        dispatch_block_cancel(_pausedByRemoteWatchdog);
        _pausedByRemoteWatchdog = NULL;
    }
    _pausedByRemoteCall = NULL;
}

// Video-dead ghost watchdog — main-queue timer that polls video download bandwidth
// and terminates the call when it stays below the floor for kVideoDeadThresholdTicks
// consecutive ticks (default 20s).
//
// Thread safety: called only from linphone_iphone_call_state, which fires on the
// main queue (Linphone's iterate queue, per `[Ios App] Using dispatch queue
// com.apple.main-thread`). The timer handler and all linphone_call_get_stats /
// linphone_call_terminate calls also run on the main queue, so no locking needed.
- (void)scheduleVideoDeadWatchdog:(LinphoneCall *)call {
    if (!call) return;
    if (_videoDeadTimer && _videoDeadCall == call) return; // already watching this call
    [self cancelVideoDeadWatchdog];
    _videoDeadCall = call;
    _videoDeadTicks = 0;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_main_queue());
    if (!timer) return;
    uint64_t interval = (uint64_t)(kVideoDeadCheckIntervalSec * NSEC_PER_SEC);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, interval),
                              interval, (uint64_t)(0.5 * NSEC_PER_SEC));
    __weak LinphoneManager *weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        LinphoneManager *s = weakSelf;
        if (!s) return;
        [s videoDeadTick];
    });
    _videoDeadTimer = timer;
    dispatch_resume(timer);
}

- (void)cancelVideoDeadWatchdog {
    if (_videoDeadTimer) {
        dispatch_source_cancel(_videoDeadTimer);
        _videoDeadTimer = NULL;
    }
    _videoDeadCall = NULL;
    _videoDeadTicks = 0;
}

// Runs on main queue. Reads live stats and terminates the call after the threshold.
- (void)videoDeadTick {
    if (!theLinphoneCore || !_videoDeadCall) {
        [self cancelVideoDeadWatchdog];
        return;
    }
    LinphoneCall *call = _videoDeadCall;
    LinphoneCallState st = linphone_call_get_state(call);
    // Only count ticks while the call is fully running. Transient Updating/Updated
    // states during re-INVITE negotiation don't count as ghost activity.
    if (st != LinphoneCallStreamsRunning) {
        return;
    }

    // Bypass rule: skip when remote video is intentionally disabled (SDP renegotiated
    // to audio-only). Local audio mute is NOT a bypass — remote video RTP is
    // independent of the local mic.
    const LinphoneCallParams *remoteParams = linphone_call_get_remote_params(call);
    BOOL remoteSendsVideo = NO;
    if (remoteParams && linphone_call_params_video_enabled(remoteParams)) {
        LinphoneMediaDirection dir = linphone_call_params_get_video_direction(remoteParams);
        remoteSendsVideo = (dir == LinphoneMediaDirectionSendOnly ||
                            dir == LinphoneMediaDirectionSendRecv);
    }
    if (!remoteSendsVideo) {
        [self cancelVideoDeadWatchdog];
        return;
    }

    LinphoneCallStats *stats = linphone_call_get_stats(call, LinphoneStreamTypeVideo);
    float downloadBw = stats ? linphone_call_stats_get_download_bandwidth(stats) : 0.0f;

    if (downloadBw < kVideoDeadBandwidthKbps) {
        _videoDeadTicks++;
        if (_videoDeadTicks >= kVideoDeadThresholdTicks) {
            LinphoneCallLog *log = linphone_call_get_call_log(call);
            const char *cCallId = log ? linphone_call_log_get_call_id(log) : NULL;
            NSString *callId = cCallId ? [NSString stringWithUTF8String:cCallId] : @"";

            // Report to CallKit first so the Recents entry shows .remoteEnded, then
            // send SIP BYE. Both happen on the main queue → no re-entrancy race with
            // the state callback (this method already runs on main).
            if (callId.length > 0) {
                [CansBase endCallAsRemoteEndedWithCallId:callId];
            }
            linphone_call_terminate(call);

            // The subsequent LinphoneCallEnd → Released transitions will call
            // cancelVideoDeadWatchdog via the state handler; do it here too for safety.
            [self cancelVideoDeadWatchdog];
        }
    } else {
        // Any healthy tick resets the counter — this makes the watchdog tolerant of
        // brief bandwidth dips (network hiccups, re-INVITE flushes).
        _videoDeadTicks = 0;
    }
}

@end

#pragma clang diagnostic pop
