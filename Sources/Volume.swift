import AudioToolbox
import CoreAudio
import Foundation

// MARK: - 시스템 음량(CoreAudio)
// AppleScript "get volume settings"는 느리고(첫 호출 200ms+), 출력 기기를 바꾸면(에어팟·외장 DAC) 엉뚱한 값을 주거나 비어 온다.
// 그래서 지금 기본 출력 기기의 음량·음소거를 CoreAudio로 직접 읽고 쓴다. 기기를 바꾸거나 키보드로 음량을 바꾸면 리스너가 바로 알려 준다.
// 예: 에어팟으로 바꾸면 기본 출력 기기 리스너가 불리고, 새 기기 음량(예 0.31)을 읽어 31%로 보인다.

final class SystemVolume {
    static let shared = SystemVolume()

    /// 값이 바뀔 때(메인 스레드) 부른다: (음량 0~100, 음소거)
    var onChange: ((Double, Bool) -> Void)?

    private var device = AudioObjectID(kAudioObjectUnknown)
    private let queue = DispatchQueue.main
    private var started = false

    private static func address(_ sel: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static let volumeAddr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    private static let muteAddr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
    private static let defaultAddr = address(kAudioHardwarePropertyDefaultOutputDevice)

    private lazy var deviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.emit() }

    func start() {
        guard !started else { emit(); return }
        started = true
        var a = Self.defaultAddr
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue) { [weak self] _, _ in
            self?.attach()
        }
        attach()
    }

    /// 기본 출력 기기를 다시 찾아 그 기기의 음량·음소거 리스너를 단다.
    private func attach() {
        if device != kAudioObjectUnknown {
            var v = Self.volumeAddr, m = Self.muteAddr
            AudioObjectRemovePropertyListenerBlock(device, &v, queue, deviceListener)
            AudioObjectRemovePropertyListenerBlock(device, &m, queue, deviceListener)
        }
        device = Self.defaultDevice()
        if device != kAudioObjectUnknown {
            var v = Self.volumeAddr, m = Self.muteAddr
            AudioObjectAddPropertyListenerBlock(device, &v, queue, deviceListener)
            AudioObjectAddPropertyListenerBlock(device, &m, queue, deviceListener)
        }
        emit()
    }

    private func emit() {
        guard let v = volume else { return }
        onChange?(v, muted)
    }

    static func defaultDevice() -> AudioObjectID {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = defaultAddr
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return id
    }

    /// 0~100. 음량을 못 바꾸는 기기(HDMI 일부)면 nil
    var volume: Double? {
        var a = Self.volumeAddr
        guard device != kAudioObjectUnknown, AudioObjectHasProperty(device, &a) else { return nil }
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, &v) == noErr else { return nil }
        return Double(v * 100).rounded()
    }

    var muted: Bool {
        var a = Self.muteAddr
        guard device != kAudioObjectUnknown, AudioObjectHasProperty(device, &a) else { return false }
        var m = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(device, &a, 0, nil, &size, &m)
        return m != 0
    }

    func setVolume(_ v: Double) {
        var a = Self.volumeAddr
        var f = Float32(max(0, min(100, v)) / 100)
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &f)
    }

    func setMuted(_ on: Bool) {
        var a = Self.muteAddr
        var m = UInt32(on ? 1 : 0)
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m)
    }
}
