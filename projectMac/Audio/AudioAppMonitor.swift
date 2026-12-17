import AppKit
import CoreAudio
import Observation

/// Enumerates apps currently producing audio, via the CoreAudio HAL process object list.
///
/// Process objects are grouped into app families (see `AppIdentity`) so a browser appears
/// once under its own name rather than once per helper.
@Observable
final class AudioAppMonitor {
    private(set) var audioApps: [AudioApp] = []

    /// Fired on the main thread after every refresh, including `start()`'s.
    var onAppsChanged: (([AudioApp]) -> Void)?

    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    /// One process starting or stopping audio can fire the listener several times.
    private var debounceWorkItem: DispatchWorkItem?
    /// The HAL never delivers change notifications for `kAudioProcessPropertyIsRunningOutput`.
    private var pollTimer: DispatchSourceTimer?
    /// `AppIdentity` resolution hits the filesystem and LaunchServices; `refresh` runs
    /// every second. Pruned to the PIDs still in the HAL list.
    private var identityCache: [pid_t: AppIdentity] = [:]

    func start() {
        guard listenerBlock == nil else { return }
        refresh()

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleRefresh()
        }
        listenerBlock = block
        AudioObjectAddPropertyListenerBlock(.system, &address, .main, block)

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.resume()
        pollTimer = timer
    }

    func stop() {
        if let block = listenerBlock {
            AudioObjectRemovePropertyListenerBlock(.system, &address, .main, block)
            listenerBlock = nil
        }
        pollTimer?.cancel()
        pollTimer = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        identityCache.removeAll()
    }

    private func scheduleRefresh() {
        debounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.refresh()
        }
        debounceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }

    private struct Family {
        let identity: AppIdentity
        var processObjectIDs: Set<AudioObjectID> = []
        /// At least one member is producing output; families without one stay hidden.
        var isPlaying = false
    }

    private func refresh() {
        guard let processIDs = try? AudioObjectID.readProcessObjectList() else { return }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundleID = Bundle.main.bundleIdentifier
        var families: [String: Family] = [:]
        var seenPIDs = Set<pid_t>()

        for objectID in processIDs {
            guard let pid = try? objectID.readProcessPID(), pid > 0, pid != ownPID else { continue }
            seenPIDs.insert(pid)

            let identity: AppIdentity
            if let cached = identityCache[pid] {
                identity = cached
            } else {
                identity = AppIdentity(pid: pid)
                identityCache[pid] = identity
            }
            guard identity.bundleID != ownBundleID else { continue }

            var family = families[identity.key] ?? Family(identity: identity)
            family.processObjectIDs.insert(objectID)
            family.isPlaying = family.isPlaying || objectID.readProcessIsRunningOutput()
            families[identity.key] = family
        }
        identityCache = identityCache.filter { seenPIDs.contains($0.key) }

        let apps = families.values
            .filter(\.isPlaying)
            .map { family in
                AudioApp(
                    id: family.identity.key,
                    name: family.identity.name,
                    bundleID: family.identity.bundleID,
                    icon: family.identity.icon,
                    isRegularApp: family.identity.isRegularApp,
                    pid: family.identity.pid,
                    processObjectIDs: family.processObjectIDs.sorted()
                )
            }
            // Regular (Dock-visible) apps first, since those are almost always what the
            // user means to visualize; menu-bar/background audio utilities sort after,
            // both groups alphabetical within themselves.
            .sorted {
                $0.isRegularApp != $1.isRegularApp ? $0.isRegularApp : $0.name < $1.name
            }

        guard apps != audioApps else { return }
        audioApps = apps
        onAppsChanged?(audioApps)
    }
}
