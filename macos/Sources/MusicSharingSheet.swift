import Combine
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
struct MusicSharingSheet: View {
    private struct Contact: Identifiable {
        let id: Data
        let profile: MusicNearbyProfile
        let peer: MusicNearbyPeer?
        let isSaved: Bool
    }

    private struct ContactSection: Identifiable {
        let id: String
        let contacts: [Contact]
    }

    @ObservedObject var nearby: MusicNearby
    let activePeer: Data?
    let pendingPeer: Data?
    let failure: String?
    let join: (MusicNearbyPeer) -> Void
    let leave: () -> Void
    let editProfile: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @SwiftUI.State private var query = ""
    @SwiftUI.State private var editsProfile = false

    init(nearby: MusicNearby, activePeer: Data?, pendingPeer: Data?, failure: String?,
         join: @escaping (MusicNearbyPeer) -> Void, leave: @escaping () -> Void,
         editProfile: (() -> Void)? = nil) {
        self.nearby = nearby
        self.activePeer = activePeer
        self.pendingPeer = pendingPeer
        self.failure = failure
        self.join = join
        self.leave = leave
        self.editProfile = editProfile
    }

    var body: some View {
        content.sheet(isPresented: $editsProfile) {
            SoundShareProfileEditor(profile: nearby.profile, save: nearby.updateProfile)
        }
    }

    private var content: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            macHeader
            contactList
        }
        .frame(width: 336, height: 345)
        .tint(MaxMusicPalette.accent)
        #else
        NavigationStack {
            contactList
                .navigationTitle("SoundShare")
                .navigationBarTitleDisplayMode(.large)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: String(localized: "Search"))
        }
        .presentationDragIndicator(.visible)
        .accessibilityAction(.escape) { dismiss() }
        #endif
    }

    #if os(macOS)
    private var macHeader: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("SoundShare", systemImage: SoundShareMark.symbol)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(String(localized: "Search for a contact"), text: $query)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(.primary.opacity(0.06), in: .capsule)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
    #endif

    private var contactList: some View {
        let groups = groupedContacts
        let showsIndex = searchTerm.isEmpty && groups.count > 1
        return List {
            if searchTerm.isEmpty {
                profileRow
            }
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(.secondary)
            }
            if groups.isEmpty {
                emptyMessage
            }
            ForEach(groups) { group in
                let section = Section(group.id) {
                    ForEach(group.contacts) { contact in
                        contactRow(contact)
                            #if os(iOS)
                            .padding(.trailing, showsIndex ? 9 : 0)
                            #endif
                    }
                }
                #if os(iOS)
                if #available(iOS 26, *), showsIndex {
                    section.sectionIndexLabel(group.id)
                } else {
                    section
                }
                #else
                section
                #endif
            }
        }
        .listStyle(.plain)
        #if os(macOS)
        .scrollContentBackground(.hidden)
        #endif
        .scrollDismissesKeyboard(.interactively)
    }

    private var profileRow: some View {
        Button {
            if let editProfile { editProfile() }
            else { editsProfile = true }
        } label: {
            HStack(spacing: 11) {
                SoundShareAvatar(profile: nearby.profile, size: 33)
                VStack(alignment: .leading, spacing: 3) {
                    Text(nearby.profile.name).font(.headline)
                    Text(String(localized: "My Profile")).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Edit My Profile"))
        .accessibilityValue(nearby.profile.name)
        .help(String(localized: "Edit My Profile"))
    }

    private var emptyMessage: some View {
        Group {
            if !searchTerm.isEmpty {
                Text(String(localized: "No Contacts Found"))
            } else if let status = nearby.status, !nearby.scanReady {
                Text(status)
            } else {
                Text(nearby.scanReady ? String(localized: "No One Nearby") : String(localized: "Looking for nearby devices…"))
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.vertical, 9)
    }

    private var searchTerm: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var groupedContacts: [ContactSection] {
        let peers = Dictionary(nearby.peers.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var contacts = Dictionary(nearby.friends.map { friend in
            (friend.key, Contact(id: friend.key, profile: friend.profile, peer: peers[friend.key], isSaved: true))
        }, uniquingKeysWith: { first, _ in first })
        for peer in nearby.peers where contacts[peer.key] == nil {
            contacts[peer.key] = Contact(id: peer.key, profile: .init(name: peer.name), peer: peer, isSaved: false)
        }
        if let offer = nearby.offer, contacts[offer.sender.key]?.isSaved != true {
            let sender = offer.sender
            contacts[sender.key] = Contact(id: sender.key, profile: sender.profile, peer: peers[sender.key], isSaved: false)
        }
        if let peer = activePeer ?? pendingPeer, contacts[peer] == nil {
            contacts[peer] = Contact(id: peer, profile: .init(name: String(localized: "Shared Listening")), peer: nil, isSaved: false)
        }
        let query = searchTerm
        let filtered = contacts.values.filter { contact in
            query.isEmpty || contact.profile.name.localizedStandardContains(query)
        }
        let grouped = Dictionary(grouping: filtered) { contact in
            let name = contact.profile.name.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
            guard let initial = name.first, initial.isLetter else { return "#" }
            return String(initial).localizedUppercase
        }
        return grouped.keys.sorted { first, second in
            if first == "#" { return false }
            if second == "#" { return true }
            return first.localizedStandardCompare(second) == .orderedAscending
        }.map { key in
            let sorted = grouped[key, default: []].sorted { first, second in
                let order = first.profile.name.localizedStandardCompare(second.profile.name)
                if order != .orderedSame { return order == .orderedAscending }
                return first.id.lexicographicallyPrecedes(second.id)
            }
            return ContactSection(id: key, contacts: sorted)
        }
    }

    private func contactRow(_ contact: Contact) -> some View {
        let inSession = activePeer == contact.id
        let isPending = pendingPeer == contact.id
        let canJoin = activePeer == nil && pendingPeer == nil && contact.peer?.canJoin == true
        let status: Presence = contact.peer?.isListening == true ? .listening
            : contact.peer != nil || inSession ? .nearby : .unavailable
        let name = contact.profile.name

        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                SoundShareAvatar(profile: contact.profile, size: 26)
                Text(name)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let color = status.color {
                    Circle().fill(color).frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(status.description)

            Button {
                if inSession || isPending { leave() }
                else if let peer = contact.peer { join(peer) }
            } label: {
                Image(systemName: inSession || isPending ? "stop.circle" : "play.circle")
                    .foregroundStyle(Color.accentColor)
                    .modifier(ContactControlTarget())
            }
            .buttonStyle(.borderless)
            .disabled(!(inSession || isPending || canJoin))
            .accessibilityLabel(inSession ? String(localized: "Leave session with \(name)")
                : isPending ? String(localized: "Cancel connection to \(name)") : String(localized: "Join \(name)"))
            .help(inSession ? String(localized: "Leave Session") : isPending ? String(localized: "Cancel Connection") : String(localized: "Join"))
            .opacity(canJoin || inSession || isPending ? 1 : 0.4)

            Button {
                if contact.isSaved {
                    nearby.removeFriend(contact.id)
                } else {
                    nearby.saveFriend(.init(key: contact.id, profile: contact.profile))
                }
            } label: {
                Image(systemName: contact.isSaved ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.plus")
                    .foregroundStyle(contact.isSaved ? Color.secondary : Color.accentColor)
                    .modifier(ContactControlTarget())
            }
            .buttonStyle(.borderless)
            .disabled(!contact.isSaved && contact.peer == nil)
            .accessibilityLabel(contact.isSaved ? String(localized: "Remove \(name) from friends") : String(localized: "Add \(name) to friends"))
            .help(contact.isSaved ? String(localized: "Remove Friend") : String(localized: "Add Friend"))
        }
    }

    private enum Presence {
        case nearby, listening, unavailable

        var color: Color? {
            switch self {
            case .nearby: .green
            case .listening: .blue
            case .unavailable: nil
            }
        }

        var description: String {
            switch self {
            case .nearby: String(localized: "Nearby")
            case .listening: String(localized: "Listening")
            case .unavailable: String(localized: "Out of Range")
            }
        }
    }
}

@MainActor
struct SoundShareProfileEditor: View {
    private let original: MusicNearbyProfile
    private let save: (MusicNearbyProfile) -> Bool
    @Environment(\.dismiss) private var dismiss
    @SwiftUI.State private var draft: MusicNearbyProfile
    @SwiftUI.State private var showsPhotoPicker = false
    @SwiftUI.State private var photoTask: Task<Void, Never>?
    @SwiftUI.State private var photoError: String?
    @SwiftUI.State private var saveFailed = false

    init(profile: MusicNearbyProfile, save: @escaping (MusicNearbyProfile) -> Bool) {
        original = profile
        self.save = save
        _draft = SwiftUI.State(initialValue: profile)
    }

    var body: some View {
        content
            .fileImporter(isPresented: $showsPhotoPicker, allowedContentTypes: [.image], onCompletion: importPhoto)
            .onDisappear { photoTask?.cancel() }
            .onChange(of: draft) { _, _ in saveFailed = false }
            #if os(iOS)
            .interactiveDismissDisabled(draft != original)
            .accessibilityAction(.escape) { dismiss() }
            #endif
    }

    private var content: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Edit Profile"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 18)
            fields
            Divider()
            HStack {
                Spacer()
                cancelButton.keyboardShortcut(.cancelAction)
                saveButton.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
        }
        .padding(.vertical, 18)
        .frame(width: 400)
        .background(Color(nsColor: .windowBackgroundColor))
        #else
        NavigationStack {
            fields
                .navigationTitle(String(localized: "Edit Profile"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { cancelButton }
                    ToolbarItem(placement: .confirmationAction) { saveButton }
                }
        }
        #endif
    }

    private var fields: some View {
        Form {
            Section {
                HStack(alignment: .center, spacing: 12) {
                    SoundShareAvatar(profile: draft)
                    VStack(alignment: .leading, spacing: 7) {
                        Button(draft.image == nil ? String(localized: "Choose Image…") : String(localized: "Change Photo…"), systemImage: "photo") {
                            showsPhotoPicker = true
                        }
                        .disabled(photoTask != nil)
                        if draft.image != nil {
                            Button(String(localized: "Remove Photo"), systemImage: "trash", role: .destructive) {
                                draft.image = nil
                                photoError = nil
                            }
                            .disabled(photoTask != nil)
                        }
                    }
                }
                if photoTask != nil { ProgressView(String(localized: "Preparing photo…")).controlSize(.small) }
                if let photoError { feedback(photoError) }
            }
            Section {
                TextField(String(localized: "Display Name"), text: $draft.name)
                    #if os(iOS)
                    .textContentType(.nickname)
                    .textInputAutocapitalization(.words)
                    #endif
                    .onSubmit(commit)
            } footer: {
                Text(String(localized: "Nearby devices can see this name."))
            }
            if draft.name != original.name, MusicNearbyProfile.nameOnNetwork(draft.name) == nil {
                feedback(String(localized: "Enter a short name without line breaks."))
            }
            if saveFailed { feedback(String(localized: "Could not save this profile.")) }
        }
        .formStyle(.grouped)
    }

    private var cancelButton: some View {
        Button(String(localized: "Cancel"), role: .cancel) { dismiss() }
    }

    private var saveButton: some View {
        Button(String(localized: "Save"), action: commit)
            .disabled(candidate == nil || photoTask != nil)
    }

    private var candidate: MusicNearbyProfile? {
        guard let name = MusicNearbyProfile.nameOnNetwork(draft.name) else { return nil }
        let profile = MusicNearbyProfile(name: name, image: draft.image)
        return profile == original ? nil : profile
    }

    private func feedback(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private func commit() {
        guard let candidate, photoTask == nil else { return }
        guard save(candidate) else { saveFailed = true; return }
        dismiss()
    }

    private func importPhoto(_ result: Result<URL, Error>) {
        guard case let .success(url) = result else {
            if case let .failure(error) = result, (error as NSError).code != NSUserCancelledError {
                photoError = String(localized: "Could not open this image.")
            }
            return
        }
        photoError = nil
        photoTask = Task { @MainActor in
            let worker = Task.detached(priority: .userInitiated) { try? MusicNearbyProfile.thumbnail(url) }
            let image = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            photoTask = nil
            if let image { draft.image = image }
            else { photoError = String(localized: "Could not prepare this image.") }
        }
    }
}

private struct ContactControlTarget: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 17, weight: .medium))
            #if os(iOS)
            .frame(width: 44, height: 44)
            #else
            .frame(width: 32, height: 30)
            #endif
            .contentShape(Rectangle())
    }
}

struct SoundShareAvatar: View {
    let profile: MusicNearbyProfile
    var size: CGFloat = 47

    var body: some View {
        Group {
            if let image = profile.image, let avatar = platformImage(image) {
                avatar.resizable().scaledToFill()
            } else {
                Circle()
                    .fill(.quaternary)
                    .overlay {
                        Text(initials)
                            .font(.system(size: max(10, size * 0.32), weight: .semibold))
                            .foregroundStyle(.secondary)
                            .minimumScaleFactor(0.7)
                            .lineLimit(1)
                            .padding(3)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private var initials: String {
        profile.name.split(whereSeparator: \.isWhitespace).prefix(2)
            .compactMap(\.first).map(String.init).joined().localizedUppercase
    }

    private func platformImage(_ data: Data) -> Image? {
        #if os(macOS)
        NSImage(data: data).map { Image(nsImage: $0) }
        #else
        UIImage(data: data).map { Image(uiImage: $0) }
        #endif
    }
}

@MainActor
struct SoundShareMark: View {
    static let symbol = "person.2.wave.2"
    let nearby: MusicNearby
    @SwiftUI.State private var hasOffer = false

    var body: some View {
        Image(systemName: Self.symbol)
            .overlay(alignment: .topTrailing) {
                if hasOffer {
                    Circle()
                        .fill(.orange)
                        .frame(width: 7, height: 7)
                        .offset(x: 2, y: -2)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("SoundShare")
            .accessibilityValue(hasOffer ? String(localized: "Invitation Received") : "")
            .onReceive(nearby.$offer.map { $0 != nil }.removeDuplicates()) { hasOffer = $0 }
    }
}

@MainActor
struct MusicSoundShareControl: View {
    let sharing: MusicSharingCoordinator
    let active: Bool
    @Binding var isPresented: Bool
    var editProfile: (() -> Void)? = nil

    var body: some View {
        Button { isPresented.toggle() } label: {
            SoundShareMark(nearby: sharing.nearby)
                .font(MusicPlayerMetrics.symbolFont)
                .frame(width: MusicPlayerMetrics.buttonWidth, height: MusicPlayerMetrics.buttonHeight)
                .contentShape(.rect)
        }
        .buttonStyle(MusicPlayerButtonStyle(selected: isPresented || active))
        .accessibilityLabel("SoundShare")
        .accessibilityAddTraits(isPresented ? .isSelected : [])
        .help(String(localized: "Listen Together with SoundShare"))
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            MusicSoundSharePopover(sharing: sharing, editProfile: editProfile)
        }
    }
}

private struct MusicSoundSharePopover: View {
    @ObservedObject var sharing: MusicSharingCoordinator
    let editProfile: (() -> Void)?

    var body: some View {
        MusicSharingSheet(nearby: sharing.nearby, activePeer: sharing.activePeer,
                          pendingPeer: sharing.pendingPeer, failure: sharing.failure,
                          join: sharing.join, leave: sharing.leave, editProfile: editProfile)
    }
}
