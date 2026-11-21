//
//  AudioMonitoringTypes.swift
//  Fonic HiFi
//
//  Created by Droid on 11/7/25.
//

import Foundation

@MainActor
protocol AudioMonitorEngineHooking: AnyObject {
    func setEngine(_ engine: AudioEngineService?)
    func startMonitoring()
    func stopMonitoring()
}

// MARK: - Retained for test doubles

// No app code produces or reads these since the monitoring runtime was
// removed. Monitor stubs in several test files still construct them from a
// leftover `getSystemAudioMetrics()`; delete both types with those methods.

public struct SystemAudioMetrics: Sendable {
    public let systemAudioCPU: Float
    public let activeAudioSessions: Int
    public let systemAudioMemory: Int64
    public let deviceInfo: AudioDeviceInfo
    public let interruptionCount: Int
    public let audioUnitLoad: Float

    public init(
        systemAudioCPU: Float,
        activeAudioSessions: Int,
        systemAudioMemory: Int64,
        deviceInfo: AudioDeviceInfo,
        interruptionCount: Int,
        audioUnitLoad: Float
    ) {
        self.systemAudioCPU = systemAudioCPU
        self.activeAudioSessions = activeAudioSessions
        self.systemAudioMemory = systemAudioMemory
        self.deviceInfo = deviceInfo
        self.interruptionCount = interruptionCount
        self.audioUnitLoad = audioUnitLoad
    }
}

public struct AudioDeviceInfo: Sendable {
    public let deviceID: String
    public let name: String
    public let sampleRate: Double
    public let bitDepth: Int
    public let channels: Int
    public let bufferSize: Int
    public let latency: TimeInterval

    public init(
        deviceID: String,
        name: String,
        sampleRate: Double,
        bitDepth: Int,
        channels: Int,
        bufferSize: Int,
        latency: TimeInterval
    ) {
        self.deviceID = deviceID
        self.name = name
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.bufferSize = bufferSize
        self.latency = latency
    }
}
