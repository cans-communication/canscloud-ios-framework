//
//  CansBase.swift
//  cansconnect
//
//  Created by Siraphop Chaisirikul on 16/2/2565 BE.
//

import Foundation
import CallKit
import linphonesw

@objc public class CansBase: NSObject {

    private var cdrUsername: String = ""
    private var cdrPassword: String = ""

    public override init() {
    }

    /// Call once before `fetchCdrHistory`. Credentials are stored on this instance only — never globally.
    @objc public func configureCdr(username: String, password: String) {
        self.cdrUsername = username
        self.cdrPassword = password
    }

    public struct CdrHistoryApi: Decodable {
        public var cdrLists: [CdrList]
        public var totalPage: Int
    }

    public struct CdrList: Decodable {
        public let answerTime: String
        public let conversationTime: String
        public let date: String
        public let status: String
        public let cdrUuid: String
        public let domainUuid: String
        public let isRecording: Bool
    }

    public struct CdrHistoryRequest {
        public let domain: String
        public let extensionSource: String
        public let extensionDestination: String
        public let page: Int

        public init(domain: String, extensionSource: String, extensionDestination: String, page: Int) {
            self.domain = domain
            self.extensionSource = extensionSource
            self.extensionDestination = extensionDestination
            self.page = page
        }
    }

    public func fetchCdrHistory(request: CdrHistoryRequest, completion: @escaping (CdrHistoryApi?) -> Void) {
        guard !cdrUsername.isEmpty else {
            print("[CansBase] fetchCdrHistory: call configureCdr(username:password:) before fetching.")
            completion(nil)
            return
        }

        let extensionSource = "extension_source=\(request.extensionSource)"
        let extension_destination = "extension_destination=\(request.extensionDestination)"
        let page = "page=\(String(request.page))"

        if let url = URL(string: "https://\(request.domain)/history?\(extensionSource)&\(extension_destination)&\(page)") {

            let credentialData = "\(cdrUsername):\(cdrPassword)".data(using: .utf8)!
            let base64Credentials = credentialData.base64EncodedString(options: [])

            var urlRequest = URLRequest(url: url)
            urlRequest.httpMethod = "GET"
            urlRequest.setValue("Basic \(base64Credentials)", forHTTPHeaderField: "Authorization")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let configuration = URLSessionConfiguration.default
            let session = URLSession(configuration: configuration)

            let task = session.dataTask(with: urlRequest, completionHandler: { (data, response, error) in
                guard let data = data, error == nil else {
                    print(error?.localizedDescription ?? "No data")
                    completion(nil)
                    return
                }

                do {
                    let decoder = JSONDecoder()
                    decoder.keyDecodingStrategy = .convertFromSnakeCase

                    let cdrHistoryApi = try decoder.decode(CdrHistoryApi.self, from: data)
                    completion(cdrHistoryApi)
                } catch {
                    print(error)
                    completion(nil)
                }
            })
            task.resume()
        } else {
            completion(nil)
        }
      }

    @objc public func startCall(addr: OpaquePointer?, isSas: Bool) {
        CallManager.instance().startCall(addr: addr, isSas: isSas)
    }

    @objc public func terminateCall(call: OpaquePointer?) {
        CallManager.instance().terminateCall(call: call)
    }

    /// Hangs up every live call, regardless of CallKit registration. Static (like
    /// wireCallManagerCore) so AppDelegate/ProviderDelegate can call it without a CansBase instance.
    ///
    /// Called from providerDidReset: CallKit already dropped its own state for these calls,
    /// so terminating the matching SIP calls here just avoids leaving them dangling with no BYE.
    ///
    /// Do NOT call from applicationDidEnterBackground — CallKit calls are meant to keep running
    /// in the background (that's the point of the "audio"/"voip" modes + PushKit); this would
    /// hang up every normal call on Home press. Use terminateCallsWithoutCallKitRegistration() there.
    @objc public static func terminateAllCalls() {
        guard let lc = CallManager.instance().lc else { return }
        for call in lc.calls {
            do {
                try call.terminate()
            } catch {
                NSLog("[CansBase] terminateAllCalls: failed to terminate a call: %@", error.localizedDescription)
            }
        }
    }

    /// Blocking hang-up of all calls from `applicationWillTerminate` (iterates the Core, never stops it).
    /// Skips a lone unanswered incoming call. Returns false if any call isn't Released by `timeout`.
    @discardableResult
    @objc public static func terminateAllCallsForAppTermination(timeout: TimeInterval = 3.5) -> Bool {
        guard let lc = CallManager.instance().lc else { return true }
        // Kept here, not re-read: a call can leave lc.calls before its BYE is on the wire.
        let calls = lc.calls
        let hasCallToEnd = calls.contains { call in
            switch call.state {
            case .IncomingReceived, .IncomingEarlyMedia, .PushIncomingReceived, .End, .Error, .Released:
                return false
            default:
                return true
            }
        }
        guard hasCallToEnd else { return true }

        let start = ProcessInfo.processInfo.systemUptime
        do {
            try lc.terminateAllCalls()
        } catch {
            NSLog("[CansBase] terminateAllCallsForAppTermination: %@", error.localizedDescription)
        }

        let minimumWait: TimeInterval = 0.3
        var elapsed: TimeInterval = 0
        var allReleased = false
        while elapsed < timeout && !(allReleased && elapsed >= minimumWait) {
            lc.iterate()
            Thread.sleep(forTimeInterval: 0.02)
            allReleased = calls.allSatisfy { $0.state == .Released }
            elapsed = ProcessInfo.processInfo.systemUptime - start
        }
        NSLog("[CansBase] terminateAllCallsForAppTermination: calls=%d released=%d elapsed=%dms",
              calls.count, allReleased ? 1 : 0, Int(elapsed * 1000))
        return allReleased
    }

    /// Hangs up only calls with no CallKit registration — i.e. answered via the direct-SIP
    /// foreground path (no CXProvider report; see AppDelegate's [CALLKIT-SKIPPED] path).
    /// CallKit-backed calls are left untouched, since they're meant to keep running in the
    /// background; a call with no CallKit UUID has no such allowance and is left orphaned
    /// (still "connected" locally, no BYE ever sent) if the app is later killed while
    /// backgrounded. Call from AppDelegate.applicationDidEnterBackground, not terminateAllCalls().
    @objc public static func terminateCallsWithoutCallKitRegistration() {
        guard let lc = CallManager.instance().lc else { return }
        let trackedUUIDs = CallManager.instance().providerDelegate?.uuids ?? [:]
        // Added calls have no CallKit call; the live one covers audio/background for all, so nothing's orphaned.
        if hasLiveCallKitCall(lc: lc, trackedUUIDs: trackedUUIDs) { return }
        for call in lc.calls {
            let callId = call.callLog?.callId ?? ""
            guard trackedUUIDs[callId] == nil else { continue }
            do {
                try call.terminate()
            } catch {
                NSLog("[CansBase] terminateCallsWithoutCallKitRegistration: failed to terminate a call: %@", error.localizedDescription)
            }
        }
    }

    /// True if any live call has no CallKit registration. Lets AppDelegate skip holding a
    /// background task when terminateCallsWithoutCallKitRegistration() has nothing to do.
    @objc public static func hasActiveCallWithoutCallKitRegistration() -> Bool {
        guard let lc = CallManager.instance().lc else { return false }
        let trackedUUIDs = CallManager.instance().providerDelegate?.uuids ?? [:]
        if hasLiveCallKitCall(lc: lc, trackedUUIDs: trackedUUIDs) { return false }
        return lc.calls.contains { trackedUUIDs[$0.callLog?.callId ?? ""] == nil }
    }

    private static func hasLiveCallKitCall(lc: Core, trackedUUIDs: [String: UUID]) -> Bool {
        return lc.calls.contains { call in
            let callId = call.callLog?.callId ?? ""
            return !callId.isEmpty && trackedUUIDs[callId] != nil && CallManager.isLiveCall(call)
        }
    }

    @objc public func acceptCall(call: OpaquePointer?, hasVideo:Bool) {
        CallManager.instance().acceptCall(call: call, hasVideo: hasVideo)
    }

    /// Step 1 of the foreground-answer audio handoff: configure AVAudioSession
    /// category/mode (.playAndRecord + .voiceChat) BEFORE accepting the call.
    /// Called from LinphoneManager.m acceptCall / acceptVideoCall right after
    /// stopForegroundRingtone deactivates the .playback session.
    /// Does NOT start Linphone's audio unit — streams don't exist yet.
    @objc public func configureLinphoneAudioSession() {
        CallManager.instance().lc?.configureAudioSession()
        NSLog("[CansBase] configureLinphoneAudioSession: AVAudioSession category/mode set (.playAndRecord + .voiceChat)")
    }

    /// Step 2 of the foreground-answer audio handoff: start Linphone's audio pipeline.
    /// Must be called AFTER RTP streams exist (i.e. at or after StreamsRunning), not
    /// before acceptWithParams. With use_callkit=1, activateAudioSession is a no-op
    /// when called before streams are created; calling it here ensures effectiveness.
    /// Also called redundantly by provider(_:didActivate:) in the background path —
    /// calling it twice is idempotent and harmless.
    @objc public func activateLinphoneAudioSession() {
        CallManager.instance().lc?.activateAudioSession(activated: true)
        NSLog("[CansBase] activateLinphoneAudioSession: audio pipeline activated (streams running)")
    }

    /// Legacy combined helper kept for callers that have not been updated.
    @objc public func configureAndActivateAudioSession() {
        configureLinphoneAudioSession()
        activateLinphoneAudioSession()
    }

    /// Routes the current incoming call through CXAnswerCallAction if CallKit has a
    /// registered UUID for it. Returns true when the request was submitted; iOS will
    /// activate the audio session via provider(_:didActivate:audioSession:) — the
    /// "blessed" VoIP audio path. Returns false when no UUID is registered (direct-SIP
    /// foreground path — caller should fall back to acceptCall directly).
    ///
    /// Call this from NativeModuleiOS.answer AFTER posting CansCallAnsweredByUser
    /// (to release the .playback ringtone session) and BEFORE any manual audio setup.
    @objc public func requestAnswerCurrentCallViaCallKit() -> Bool {
        guard let lc = CallManager.instance().lc else { return false }
        guard let call = lc.calls.first(where: {
            $0.state == .IncomingReceived || $0.state == .IncomingEarlyMedia
        }) else { return false }

        // Look up the CallKit UUID by SIP call-id. The push-wakeup path may have
        // registered the UUID under the empty-string placeholder before the INVITE
        // arrived — check that too.
        let callId = call.callLog?.callId ?? ""
        let uuid = CallManager.instance().providerDelegate?.uuids[callId]
               ?? CallManager.instance().providerDelegate?.uuids[""]

        guard let uuid = uuid else {
            NSLog("[CansBase] requestAnswerCurrentCallViaCallKit: no CallKit UUID for callId=%@ — returning false", callId)
            return false
        }

        let transaction = CXTransaction(action: CXAnswerCallAction(call: uuid))
        CallManager.instance().requestTransaction(transaction, action: "answer")
        NSLog("[CansBase] requestAnswerCurrentCallViaCallKit: CXAnswerCallAction requested for uuid=%@", uuid.uuidString)
        return true
    }

    public func configureSwift() {
        // 🛑 temporary fix Bypass Problem App Group from Apple Developer
        /*
        let filename = "linphonerc-factory"
        guard
            let path = Bundle.main.path(forResource: filename.fileName(), ofType: filename.fileExtension())
        else { return }
        do {
            let factoryConfigFilename = try String(contentsOfFile: path, encoding: String.Encoding.utf8)

            guard let config = Config.newForSharedCore(
                appGroupId: "group.cc.cans.canscloud.msgNotification",
                configFilename: "linphonerc",
                factoryConfigFilename: factoryConfigFilename
            ) else { return }

            let _ = try Factory.Instance.createSharedCoreWithConfig(
                config: config,
                systemContext: nil,
                appGroupId: "group.cc.cans.canscloud.msgNotification",
                mainCore: true
            )
        } catch {
            print(error)
        }
        */
        print("[CansBase] configureSwift bypassed due to App Group limitations.")
    }

    @objc public func setCore(core: OpaquePointer) {
        CallManager.instance().setCore(core: core)
        CoreManager.instance().setCore(core: core)
    }

    /// Called from LinphoneManager.m after linphone_core_start to wire CallManager.lc.
    /// Static so ObjC can call [CansBase wireCallManagerCore:theLinphoneCore] without
    /// needing CallManager (which is internal-only) in the generated ObjC header.
    @objc public static func wireCallManagerCore(_ core: OpaquePointer) {
        CallManager.instance().setCore(core: core)
    }

    /// Host-app hook for CallKit's caller name. Called on main with remote/local SIP URIs; return nil/blank
    /// to keep the SIP name. Must be sync and cheap; set in `didFinishLaunching` before PushKit registers.
    /// Not applied to the push-only "Calling" placeholder (replaced on `.IncomingReceived`).
    @objc public static var callerDisplayNameResolver: ((_ remoteUri: String, _ localUri: String) -> String?)?

    /// Called from AppDelegate's PKPushRegistryDelegate when a VoIP push arrives.
    /// Must be called synchronously on the main thread before the PushKit completion handler returns.
    /// hasVideo should be parsed from the push payload; defaults to false (audio) when absent.
    @objc public static func reportIncomingVoIPCall(callId: String, hasVideo: Bool = false) {
        CallManager.instance().displayIncomingCall(callId: callId, hasVideo: hasVideo)
    }

    /// Foreground variant: satisfies the iOS 13+ PushKit reportNewIncomingCall mandate
    /// while ensuring the CallKit banner never renders. The end is issued from inside
    /// reportNewIncomingCall's completion handler (via CallInfo.silenceCallKitUI), which
    /// is the only race-free moment to dismiss the just-reported call.
    ///
    /// Use this instead of reportIncomingVoIPCall + endIncomingCallInCallKit when
    /// UIApplication.applicationState == .active and the app draws its own incoming-call UI.
    @objc public static func reportIncomingVoIPCallSilencingUI(callId: String, hasVideo: Bool = false) {
        CallManager.instance().displayIncomingCall(callId: callId, hasVideo: hasVideo, silenceUI: true)
    }

    /// Immediately ends the CallKit representation of a just-reported incoming call.
    /// Prefer reportIncomingVoIPCallSilencingUI for the foreground path — that variant
    /// avoids the race where the end call fires before reportNewIncomingCall completes,
    /// which leaves the banner rendered and un-dismissed.
    @objc public static func endIncomingCallInCallKit(callId: String) {
        guard let uuid = CallManager.instance().providerDelegate?.uuids[callId] else { return }
        CallManager.instance().providerDelegate?.endCall(uuid: uuid, reason: .answeredElsewhere)
    }

    /// Reports the call to CallKit with `.remoteEnded` reason. Used by the video-dead
    /// ghost watchdog in `LinphoneManager.videoDeadTick` when remote video RTP stays
    /// below the floor for 20s. Caller is responsible for the SIP-layer terminate
    /// (`linphone_call_terminate`); this only clears the CallKit UI so the Recents
    /// entry attributes the drop to the remote peer.
    ///
    /// Thread safety: CXProvider is thread-safe; the watchdog invokes this on the
    /// main queue where the rest of the Linphone iterate loop runs. Safe to call
    /// multiple times — `endCall` no-ops after the first call for a given UUID.
    @objc(endCallAsRemoteEndedWithCallId:)
    public static func endCallAsRemoteEnded(callId: String) {
        guard let uuid = CallManager.instance().providerDelegate?.uuids[callId] else {
            return
        }
        CallManager.instance().providerDelegate?.endCall(uuid: uuid, reason: .remoteEnded)
    }

    /// Ensures the Linphone core is initialized and processes the push callId.
    /// Call early in didFinishLaunchingWithOptions (callId = "") to pre-warm the core,
    /// and again from the PushKit handler with the real callId.
    /// LinphoneManager.+load registers the observer before main() runs, so the
    /// notification is never lost regardless of when this is called.
    @objc public static func initializeCoreForPushWakeup(callId: String) {
        NotificationCenter.default.post(
            name: NSNotification.Name("CansEarlyVoIPPushWakeup"),
            object: nil,
            userInfo: ["callId": callId]
        )
    }

    @objc public func configure() {
    }

    @objc public func registerWithObjC() {
    }
}

extension String {
    func fileName() -> String {
        return URL(fileURLWithPath: self).deletingPathExtension().lastPathComponent
    }

    func fileExtension() -> String {
        return URL(fileURLWithPath: self).pathExtension
    }
}
