//
//  ProfileCardTrustTests.swift
//  MeshtasticTests
//
//  Anyone with a group's key can send a profile card under any node number. A group card
//  is kept only for a member of that group (they posted in it, their card was kept from it, or
//  it is a card back that came soon after mine went there), and never for someone whose card
//  has to come from their own key: a private card already in hand, a saved contact, or
//  someone I have private messages with. Their real card still arrives privately.
//

import Testing
import Foundation
import SwiftData
import MeshtasticProtobufs
@testable import Meshtastic

@Suite("Which group cards are kept")
struct GroupCardRuleTests {

	@Test func aGroupMemberWhoHasPostedIsTaken() {
		#expect(ProfileRules.acceptsGroupCard(cardCamePrivately: false, savedContact: false, privateChat: false, memberEvidence: true))
	}

	@Test func someoneWhoHasNeverPostedInTheGroupIsNot() {
		// A DM contact outside the group, named by a group member.
		#expect(!ProfileRules.acceptsGroupCard(cardCamePrivately: false, savedContact: false, privateChat: false, memberEvidence: false))
	}

	@Test func aSavedContactIsNeverNamedByAGroup() {
		#expect(!ProfileRules.acceptsGroupCard(cardCamePrivately: false, savedContact: true, privateChat: false, memberEvidence: true))
		#expect(!ProfileRules.acceptsGroupCard(cardCamePrivately: false, savedContact: true, privateChat: false, memberEvidence: false))
	}

	@Test func someoneIMessagePrivatelyIsNeverNamedByAGroup() {
		// A stock Meshtastic DM partner never sends a card, so any group card for them is someone else's.
		#expect(!ProfileRules.acceptsGroupCard(cardCamePrivately: false, savedContact: false, privateChat: true, memberEvidence: true))
	}

	@Test func aPrivateCardIsNeverReplacedByAGroupOne() {
		#expect(!ProfileRules.acceptsGroupCard(cardCamePrivately: true, savedContact: false, privateChat: false, memberEvidence: true))
	}

	@Test func aRefusedCardIsAskedForPrivatelyWhenTheyCanBeReached() {
		let heard = ProfileCard(displayName: "Bob", emoji: "🦊", color: 1, photoVersion: 0)
		// A silent group member, or a Pangea friend I saved: their own app answers the private ask.
		#expect(ProfileRules.asksForCard(heard: heard, stored: nil, canReachDirectly: true))
		// No key for them: nothing goes out, and nothing is stored.
		#expect(!ProfileRules.asksForCard(heard: heard, stored: nil, canReachDirectly: false))
	}
}

@Suite("Saved contacts and group cards")
@MainActor
struct SavedContactCardTests {

	private func folder() -> URL {
		FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
	}

	@Test func aGroupCannotNameASavedContact() {
		let store = ProfileStore(folder: folder())
		store.setContact(true, for: 7, radioName: "Bear Radio")
		let forged = ProfileCard(displayName: "Trusted Admin", emoji: "🛡️", color: 4, photoVersion: 77)

		#expect(!store.receivedCard(forged, from: 7, channel: 1, groupKey: "1:Hike:9"))
		#expect(store.profile(7)?.card == nil)
		#expect(store.profile(7)?.lastChannel == nil)
		#expect(store.profile(7)?.lastGroupKey == nil)
		#expect(store.name(num: 7, radioName: "Bear Radio") == "Bear Radio")
		// No photo is offered from the forged card either.
		#expect(store.profile(7)?.hasPhotoOffer == false)
	}

	@Test func aSavedContactsOwnPrivateCardIsStillKept() {
		let store = ProfileStore(folder: folder())
		store.setContact(true, for: 7, radioName: "Bear Radio")
		let real = ProfileCard(displayName: "Bear", emoji: "🐻", color: 2, photoVersion: 0)

		#expect(store.receivedCard(real, from: 7, channel: nil))
		#expect(store.profile(7)?.card == real)
		#expect(store.profile(7)?.cardSource == .direct)
		#expect(store.name(num: 7, radioName: "Bear Radio") == "Bear")
	}

	@Test func aGroupCardKeptBeforeSavingStaysUntilTheirOwnReplacesIt() {
		let store = ProfileStore(folder: folder())
		let fromGroup = ProfileCard(displayName: "Bear", emoji: "", color: 0, photoVersion: 0)
		#expect(store.receivedCard(fromGroup, from: 7, channel: 1, groupKey: "1:Hike:9"))
		store.setContact(true, for: 7, radioName: "Bear Radio")

		let later = ProfileCard(displayName: "Someone Else", emoji: "", color: 0, photoVersion: 0)
		#expect(!store.receivedCard(later, from: 7, channel: 1, groupKey: "1:Hike:9"))
		#expect(store.profile(7)?.card == fromGroup)

		let own = ProfileCard(displayName: "Bear 2", emoji: "", color: 0, photoVersion: 0)
		#expect(store.receivedCard(own, from: 7, channel: nil))
		#expect(store.profile(7)?.card == own)
	}

	@Test func ordinaryGroupMembersStillUpdateFromTheGroup() {
		let store = ProfileStore(folder: folder())
		let v1 = ProfileCard(displayName: "Sam", emoji: "", color: 0, photoVersion: 0)
		let v2 = ProfileCard(displayName: "Sammy", emoji: "🦊", color: 3, photoVersion: 0)
		#expect(store.receivedCard(v1, from: 5, channel: 2, groupKey: "2:Hike:123"))
		#expect(store.receivedCard(v2, from: 5, channel: 2, groupKey: "2:Hike:123"))
		#expect(store.profile(5)?.card == v2)
		#expect(store.profile(5)?.lastGroupKey == "2:Hike:123")
		#expect(store.name(num: 5, radioName: "Radio Sam") == "Sammy")
	}
}

@Suite("Group membership for cards")
@MainActor
struct GroupMembershipTests {

	@Test func aCardAlreadyTakenFromTheSameGroupCountsAsMembership() {
		var profile = ContactProfile()
		profile.card = ProfileCard(displayName: "Sam", emoji: "", color: 0, photoVersion: 0)
		profile.cardSource = .group
		profile.lastChannel = 2
		profile.lastGroupKey = "2:Hike:123"
		#expect(ProfileRules.keptCardInGroup(profile, groupKey: "2:Hike:123"))
		// Another group in the same slot, or a group with no key, says nothing about them.
		#expect(!ProfileRules.keptCardInGroup(profile, groupKey: "2:Run:456"))
		#expect(!ProfileRules.keptCardInGroup(profile, groupKey: nil))
		// A card that came privately isn't group membership.
		profile.cardSource = .direct
		#expect(!ProfileRules.keptCardInGroup(profile, groupKey: "2:Hike:123"))
		#expect(!ProfileRules.keptCardInGroup(nil, groupKey: "2:Hike:123"))
	}

	@Test func aCardSoonAfterMineWentToTheGroupCountsAsACardBack() {
		// A newcomer has none of the members' earlier posts, so their cards back are taken on timing.
		let sent = Date(timeIntervalSince1970: 1_000_000)
		#expect(ProfileRules.answersMyCard(lastSent: sent, now: sent))
		#expect(ProfileRules.answersMyCard(lastSent: sent, now: sent.addingTimeInterval(14)))
		#expect(ProfileRules.answersMyCard(lastSent: sent, now: sent.addingTimeInterval(ProfileOutbox.groupCardBackWindow)))
		#expect(!ProfileRules.answersMyCard(lastSent: sent, now: sent.addingTimeInterval(ProfileOutbox.groupCardBackWindow + 1)))
		// The clock was set back, or I never sent my card there.
		#expect(!ProfileRules.answersMyCard(lastSent: sent, now: sent.addingTimeInterval(-1)))
		#expect(!ProfileRules.answersMyCard(lastSent: nil, now: sent))
		// The window covers the slowest card back.
		#expect(ProfileOutbox.groupCardBackWindow > ProfileOutbox.cardBackToGroup.upperBound)
	}

	@Test func aCardBackNeverNamesSomeoneWhoseCardMustComeFromTheirKey() {
		// The timing makes them a member, nothing more.
		#expect(ProfileRules.acceptsGroupCard(cardCamePrivately: false, savedContact: false, privateChat: false, memberEvidence: true))
		#expect(!ProfileRules.acceptsGroupCard(cardCamePrivately: true, savedContact: false, privateChat: false, memberEvidence: true))
		#expect(!ProfileRules.acceptsGroupCard(cardCamePrivately: false, savedContact: true, privateChat: false, memberEvidence: true))
		#expect(!ProfileRules.acceptsGroupCard(cardCamePrivately: false, savedContact: false, privateChat: true, memberEvidence: true))

		// And the store itself still refuses a group card over a private one or for a contact.
		let store = ProfileStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
		let own = ProfileCard(displayName: "Bear", emoji: "", color: 0, photoVersion: 0)
		let forged = ProfileCard(displayName: "Admin", emoji: "", color: 0, photoVersion: 0)
		#expect(store.receivedCard(own, from: 7, channel: nil))
		#expect(!store.receivedCard(forged, from: 7, channel: 1, groupKey: "1:Hike:9"))
		#expect(store.profile(7)?.card == own)
		store.setContact(true, for: 8, radioName: "Fox Radio")
		#expect(!store.receivedCard(forged, from: 8, channel: 1, groupKey: "1:Hike:9"))
	}

	@Test func theStoreRemembersWhenMyCardWentToEachGroup() throws {
		let store = ProfileStore(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
		#expect(store.lastGroupSend("1:Hike:9") == nil)
		let before = Date()
		store.markGroupSent("1:Hike:9", version: 3)
		let sent = try #require(store.lastGroupSend("1:Hike:9"))
		#expect(sent >= before && sent <= Date())
		// Another group, or the same slot under another key, has no send.
		#expect(store.lastGroupSend("1:Hike:10") == nil)
		#expect(store.lastGroupSend("2:Hike:9") == nil)
	}

	/// Runs the membership query on the app's real schema: group posts count, private messages on
	/// the same slot index and posts in other slots don't.
	@Test func postingInTheGroupIsMembershipAndPrivateMessagesAreNot() throws {
		let container = try ModelContainer(
			for: Schema(MeshtasticSchema.allModels),
			configurations: ModelConfiguration(isStoredInMemoryOnly: true)
		)
		let context = container.mainContext
		let member = UserEntity()
		member.num = 0x0D11_0001
		let directOnly = UserEntity()
		directOnly.num = 0x0D11_0002
		let me = UserEntity()
		me.num = 0x0D11_0003
		for user in [member, directOnly, me] {
			context.insert(user)
		}

		func message(_ id: Int64, from user: UserEntity, to recipient: UserEntity?, channel: Int32) {
			let entry = MessageEntity()
			entry.messageId = id
			entry.fromUser = user
			entry.toUser = recipient
			entry.channel = channel
			entry.messagePayload = "hi"
			context.insert(entry)
		}
		// More private messages on slot 2 than one page holds, then one group post.
		for id in 0..<60 {
			message(Int64(0x0D11_1000 + id), from: member, to: me, channel: 2)
		}
		message(0x0D11_2000, from: member, to: nil, channel: 2)
		message(0x0D11_2001, from: directOnly, to: me, channel: 2)
		message(0x0D11_2002, from: directOnly, to: nil, channel: 3)
		try context.save()

		#expect(ProfileSync.hasPosted(member.num, in: 2, context: context))
		#expect(!ProfileSync.hasPosted(member.num, in: 3, context: context))
		#expect(!ProfileSync.hasPosted(directOnly.num, in: 2, context: context))
		#expect(ProfileSync.hasPosted(directOnly.num, in: 3, context: context))
	}
}
