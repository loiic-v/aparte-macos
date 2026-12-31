import AparteCore
import CoreAudio
import Foundation

/// Watches CoreAudio and reports when a matching dictation process starts or stops capturing.
///
/// Listens to `DeviceIsRunningSomewhere` on the default input device (re-attached when the default
/// changes), to the process list, and to `IsRunningInput` on every process, so a dictation app
/// using a non-default mic is still caught. Each event re-reads the process list; the result is
/// only reported when it changes. A slow poll is a safety net for missed notifications.
final class AudioMonitor {
    private let matcher: BundleMatcher
    private let onChange: (Bool) -> Void
    private let queue = DispatchQueue.main
    private var inputDevice: AudioObjectID = 0
    private var watchedProcesses = Set<AudioObjectID>()
    private var lastState: Bool?
    private var pollTimer: Timer?

    init(matcher: BundleMatcher, onChange: @escaping (Bool) -> Void) {
        self.matcher = matcher
        self.onChange = onChange
    }

    func start() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        listen(system, kAudioHardwarePropertyDefaultInputDevice) { [weak self] in self?.attachDefaultInput() }
        listen(system, kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.refreshProcesses() }
        attachDefaultInput()
        refreshProcesses()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.evaluate() }
    }

    static func processes() -> [AudioProcess] {
        objectIDs().map { id in
            AudioProcess(pid: read(id, kAudioProcessPropertyPID, as: pid_t.self) ?? -1,
                         bundleID: readString(id, kAudioProcessPropertyBundleID),
                         isRunningInput: (read(id, kAudioProcessPropertyIsRunningInput, as: UInt32.self) ?? 0) != 0)
        }
    }

    static func defaultInputDevice() -> AudioObjectID {
        read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, as: AudioObjectID.self) ?? 0
    }

    static func isRunningSomewhere(_ device: AudioObjectID) -> Bool {
        (read(device, kAudioDevicePropertyDeviceIsRunningSomewhere, as: UInt32.self) ?? 0) != 0
    }

    // MARK: - Private

    private func attachDefaultInput() {
        let device = Self.defaultInputDevice()
        if device != inputDevice, device != 0 {
            inputDevice = device
            // Listeners on a previous device are harmless: every callback just re-evaluates.
            listen(device, kAudioDevicePropertyDeviceIsRunningSomewhere) { [weak self] in self?.evaluate() }
        }
        evaluate()
    }

    private func refreshProcesses() {
        for id in Self.objectIDs() where !watchedProcesses.contains(id) {
            watchedProcesses.insert(id)
            listen(id, kAudioProcessPropertyIsRunningInput) { [weak self] in self?.evaluate() }
        }
        evaluate()
    }

    private func evaluate() {
        let active = Detection.isDictating(Self.processes(), matcher: matcher)
        guard active != lastState else { return }
        let isFirst = lastState == nil
        lastState = active
        if isFirst && !active { return } // idle at startup: nothing to report
        onChange(active)
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ handler: @escaping () -> Void) {
        var address = Self.address(selector)
        let status = AudioObjectAddPropertyListenerBlock(object, &address, queue) { _, _ in handler() }
        if status != noErr { Log.write("listener \(selector) on \(object) failed: \(status)") }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func objectIDs() -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, as: T.Type) -> T? {
        var address = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer) == noErr else { return nil }
        return pointer.pointee
    }

    private static func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
