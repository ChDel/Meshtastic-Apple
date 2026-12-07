//
//  SerialTransport.swift
//  Meshtastic
//
//  Created by Jake Bordens on 7/22/25.
//

#if targetEnvironment(macCatalyst)

import Foundation
import OSLog
import IOKit.serial
import SwiftUI

class SerialTransport: Transport {

	let type: TransportType = .serial
	var status: TransportStatus = .uninitialized

	// Transport Properties
	let requiresPeriodicHeartbeat = true
	let supportsManualConnection = false

	var portsAlreadyNotified = [String]()
	/// Each notified port's identity on its plug-in (`Device.plugIdentity`), by path.
	var notifiedPlugIdentities = [String: String]()
	var discoveryTask: Task<Void, Never>?
	
	func discoverDevices() -> AsyncStream<DiscoveryEvent> {
		AsyncStream { cont in
			self.status = .discovering
			self.discoveryTask = Task {
				while !Task.isCancelled {
					let ports = self.getSerialPorts()
					for port in ports {
						let id = port.path.toUUIDFormatHash()
						// Found, or unplugged and plugged in again between two looks: it's reported
						// again with its new identity (T473).
						if !portsAlreadyNotified.contains(port.path) || notifiedPlugIdentities[port.path] != port.plugIdentity {
							Logger.transport.info("🔱 [Serial] Port \(port.path, privacy: .public) found (\(port.plugIdentity, privacy: .public)).")
							var newDevice = Device(id: id,
												   name: port.path.components(separatedBy: "/").last ?? port.path,
												transportType: .serial,
												identifier: port.path)
							newDevice.plugIdentity = port.plugIdentity
							cont.yield(.deviceFound(newDevice))
							if !portsAlreadyNotified.contains(port.path) {
								portsAlreadyNotified.append(port.path)
							}
							notifiedPlugIdentities[port.path] = port.plugIdentity
						}
					}
					let paths = ports.map(\.path)
					for knownPort in portsAlreadyNotified where !paths.contains(knownPort) {
						// Previosuly seen port is no longer available
						Logger.transport.info("🔱 [Serial] Port \(knownPort, privacy: .public) is no longer connected.")
						let uuid = knownPort.toUUIDFormatHash()
						cont.yield(.deviceLost(uuid))
						portsAlreadyNotified.removeAll(where: {$0 == knownPort})
						notifiedPlugIdentities.removeValue(forKey: knownPort)
					}
					try? await Task.sleep(for: .seconds(5))
				}
			}
			cont.onTermination = { _ in
				self.discoveryTask?.cancel()
				self.discoveryTask = nil
				self.portsAlreadyNotified.removeAll()
				self.notifiedPlugIdentities.removeAll()
				self.status = .ready
			}
		}
	}

//  DEPRICATED: old approach is just matching filenames
//	private func getSerialPorts() -> [String] {
//		do {
//			let dev = "/dev"
//			let contents = try FileManager.default.contentsOfDirectory(atPath: dev)
//			return contents.filter { $0.hasPrefix("cu.") || $0.hasPrefix("tty.") }.map { dev + "/" + $0 }
//		} catch {
//			Logger.transport.error("[Serial] Error listing /dev: \(error, privacy: .public)")
//			return []
//		}
//	}

	/// A USB serial port, with its identity on this plug-in (`Device.plugIdentity`, T473).
	private struct SerialPort {
		let path: String
		let plugIdentity: String
	}

	// New approach, return only specific USB serial devices
	private func getSerialPorts() -> [SerialPort] {
		var serialPortIterator: io_iterator_t = 0
		var ports: [SerialPort] = []

		// Create a matching dictionary for all serial BSD services
		guard let matchingDict = IOServiceMatching(kIOSerialBSDServiceValue) as? [String: Any] else {
			return []
		}
		_ = matchingDict.merging([kIOSerialBSDTypeKey: kIOSerialBSDAllTypes]) { _, new in new }

		// Get the iterator for matching services
		let result = IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict as CFDictionary, &serialPortIterator)
		if result != KERN_SUCCESS {
			return []
		}
		defer { IOObjectRelease(serialPortIterator) }

		// Iterate through services and extract callout paths (/dev/cu.xxx) only if they have a USB Serial Number property
		var serialService: io_object_t = 0
		let usbSerialKey = "USB Serial Number" as CFString
		let searchOptions: IOOptionBits = UInt32(kIORegistryIterateRecursively | kIORegistryIterateParents)

		repeat {
			serialService = IOIteratorNext(serialPortIterator)
			if serialService != 0 {
				// Check for USB Serial Number in the service or its parents
				if let usbSerialNumber = IORegistryEntrySearchCFProperty(serialService, kIOServicePlane, usbSerialKey, kCFAllocatorDefault, searchOptions) {
					// Property exists, so this is a USB serial device; get the path
					if let path = IORegistryEntryCreateCFProperty(serialService, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0).takeRetainedValue() as? String {
						// New for every plug-in of the port, with the serial number of what's plugged in.
						var entryID: UInt64 = 0
						IORegistryEntryGetRegistryEntryID(serialService, &entryID)
						ports.append(SerialPort(path: path, plugIdentity: "\(entryID) \((usbSerialNumber as? String) ?? "")"))
					}
				}
				IOObjectRelease(serialService)
			}
		} while serialService != 0

		return ports.sorted { $0.path < $1.path }  // Sort for consistent UX
	}

	func connect(to device: Device) async throws -> any Connection {
		return SerialConnection(path: device.identifier)
	}
	
	func device(forManualConnection: String) -> Device? {
		return nil
	}
	
	func manuallyConnect(toDevice: Device) async throws {
		Logger.transport.error("🔱 [USB] This transport does not support manual connections")
	}
}
#endif
