//
//  ChannelKeyTests.swift
//  MeshtasticTests
//
//  Copyright(c) Meshtastic 2026.
//

import Foundation
import MeshtasticProtobufs
import Testing
@testable import Meshtastic

@Suite("Channel key (feature 021)")
struct ChannelKeyTests {
	private let longFast = Int32(Config.LoRaConfig.ModemPreset.longFast.rawValue)
	private let mediumFast = Int32(Config.LoRaConfig.ModemPreset.mediumFast.rawValue)
	private let defaultShorthand = Data([0x01])

	private func key(_ name: String?, _ psk: Data?, secondary: Bool = false, primary: Data? = nil, usePreset: Bool = true, preset: Int32? = nil) -> String {
		ChannelIdentity.key(name: name, psk: psk, isSecondary: secondary, primaryPSK: primary, usePreset: usePreset, modemPreset: preset ?? longFast)
	}

	// MARK: - The same channel as main's ChannelIdentity

	@Test("Two slots have the same key exactly when main's ChannelIdentity says they're the same channel")
	func followsMainsIdentity() {
		struct Slot {
			let name: String?
			let psk: Data?
			let preset: Int32
		}
		let psk = Data((0..<32).map { UInt8($0) })
		let slots = [
			Slot(name: "", psk: defaultShorthand, preset: longFast), Slot(name: nil, psk: defaultShorthand, preset: longFast),
			Slot(name: "LongFast", psk: ChannelIdentity.defaultPSK, preset: longFast), Slot(name: "", psk: defaultShorthand, preset: mediumFast),
			Slot(name: "Hikers", psk: psk, preset: longFast), Slot(name: "Hikers", psk: psk, preset: mediumFast),
			Slot(name: "Bikers", psk: psk, preset: longFast), Slot(name: "Open", psk: nil, preset: longFast),
			Slot(name: "Open", psk: Data([0x00]), preset: longFast)
		]
		for lhs in slots {
			for rhs in slots {
				let sameIdentity = ChannelIdentity(name: lhs.name, psk: lhs.psk, usePreset: true, modemPreset: lhs.preset)
					== ChannelIdentity(name: rhs.name, psk: rhs.psk, usePreset: true, modemPreset: rhs.preset)
				#expect((key(lhs.name, lhs.psk, preset: lhs.preset) == key(rhs.name, rhs.psk, preset: rhs.preset)) == sameIdentity)
			}
		}
	}

	// MARK: - The default channel

	@Test func defaultChannelIsTheSameOnEveryRadio() {
		#expect(key("", defaultShorthand) == key(nil, defaultShorthand))
		#expect(key("", defaultShorthand).hasSuffix(":LongFast"))
	}

	@Test func explicitPresetNameAndFullDefaultKeyIsTheSameChannel() {
		// On air the firmware hashes the resolved name and key, so spelling both out is the same channel.
		#expect(key("LongFast", ChannelIdentity.defaultPSK) == key("", defaultShorthand))
	}

	@Test func unnamedPrimaryOnDifferentPresetsIsDifferent() {
		#expect(key("", defaultShorthand, preset: longFast) != key("", defaultShorthand, preset: mediumFast))
	}

	@Test func withoutAPresetAnUnnamedChannelIsCustom() {
		#expect(key("", defaultShorthand, usePreset: false).hasSuffix(":Custom"))
		#expect(key("", defaultShorthand, usePreset: false) == key("", defaultShorthand, usePreset: false, preset: mediumFast))
	}

	// MARK: - Custom channels

	@Test("A named channel is the same on any preset: the mesh isn't part of it, as on main")
	func sameNameAndKeyIsTheSameChannel() {
		let psk = Data((0..<32).map { UInt8($0) })
		#expect(key("Hikers", psk) == key("Hikers", psk, preset: mediumFast))
	}

	@Test func sameNameWithADifferentKeyIsDifferent() {
		let first = Data((0..<32).map { UInt8($0) })
		var second = first
		second[31] ^= 0xFF
		#expect(key("Hikers", first) != key("Hikers", second))
	}

	@Test func differentNameWithTheSameKeyIsDifferent() {
		let psk = Data((0..<16).map { UInt8($0) })
		#expect(key("Hikers", psk) != key("Bikers", psk))
	}

	@Test func namesAreCaseSensitiveLikeTheFirmwareHash() {
		#expect(key("hikers", defaultShorthand) != key("Hikers", defaultShorthand))
	}

	// MARK: - Key shorthand and padding

	@Test func shorthandIndexShiftsTheDefaultKeysLastByte() {
		let second = ChannelIdentity.effectivePSK(Data([0x02]))
		#expect(second.count == 16)
		#expect(second.last == ChannelIdentity.defaultPSK.last! + 1)
		#expect(key("", Data([0x02])) != key("", defaultShorthand))
	}

	@Test func shorthandZeroAndEmptyPrimaryMeanNoEncryption() {
		#expect(key("Open", Data([0x00])) == key("Open", nil))
		#expect(key("Open", Data()) == key("Open", nil))
		#expect(key("Open", nil).contains(":open:"))
	}

	@Test("A secondary without a key uses the primary's, as the firmware does")
	func secondaryWithoutAKeyUsesThePrimaryKey() {
		let primary = Data((0..<32).map { UInt8($0) })
		#expect(key("Side", nil, secondary: true, primary: primary) == key("Side", primary))
		#expect(key("Side", nil, secondary: true, primary: defaultShorthand) == key("Side", defaultShorthand))
		// Under two different primary keys it's two channels.
		#expect(key("Side", nil, secondary: true, primary: primary) != key("Side", nil, secondary: true, primary: defaultShorthand))
		// The primary itself can't borrow: empty is no encryption.
		#expect(key("Main", nil, primary: primary) == key("Main", Data([0x00])))
	}

	@Test func shortKeysArePaddedLikeTheFirmware() {
		#expect(key("Pad", Data([1, 2, 3])) == key("Pad", Data([1, 2, 3]) + Data(count: 13)))
		#expect(key("Pad", Data(count: 20)) == key("Pad", Data(count: 32)))
	}

	// MARK: - Format

	@Test func keyNeverContainsTheSecret() {
		let psk = Data((0..<32).map { UInt8($0) })
		let value = key("Hikers", psk)
		#expect(value.hasPrefix("\(ChannelIdentity.keyVersion):"))
		#expect(!value.contains(psk.map { String(format: "%02x", $0) }.joined()))
	}

	@Test func entityKeyReadsTheRoleAndSettings() {
		let channel = ChannelEntity()
		channel.name = "Side"
		channel.psk = nil
		channel.role = Int32(Channel.Role.secondary.rawValue)
		let primary = Data((0..<16).map { UInt8($0) })
		#expect(channel.identityKey(primaryPSK: primary, usePreset: true, modemPreset: longFast) == key("Side", primary))
	}

	// MARK: - Keys from earlier builds

	@Test("A c1 or c2 key becomes the current key of the same channel; the c2 mesh goes")
	func legacyKeysConvert() {
		let current = key("Hikers", Data((0..<32).map { UInt8($0) }))
		let tail = current.dropFirst("\(ChannelIdentity.keyVersion):".count)
		#expect(ChannelIdentity.currentKey(fromLegacy: "c1:\(tail)") == current)
		#expect(ChannelIdentity.currentKey(fromLegacy: "c2:r1.p0.906875:\(tail)") == current)
		#expect(ChannelIdentity.currentKey(fromLegacy: "c2:?:\(tail)") == current)
		// A name with colons keeps them.
		#expect(ChannelIdentity.currentKey(fromLegacy: "c2:r1.p0.906875:open:a:b") == "c3:open:a:b")
		#expect(ChannelIdentity.isLegacy("c1:open:x"))
		#expect(!ChannelIdentity.isLegacy(current))
		#expect(ChannelIdentity.currentKey(fromLegacy: current) == nil)
	}
}
