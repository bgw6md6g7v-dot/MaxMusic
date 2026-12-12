import SwiftUI

struct MaxMusicProfileButton: View {
    @ObservedObject var nearby: MusicNearby
    let compact: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: compact ? 0 : 7) {
                SoundShareAvatar(profile: nearby.profile, size: 28)
                if !compact {
                    Text(nearby.profile.name).font(.system(size: 13)).lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? 0 : 18)
            .frame(maxWidth: .infinity, minHeight: 57, alignment: compact ? .center : .leading)
            .contentShape(.rect)
        }
        .buttonStyle(ProfileButtonStyle())
        .accessibilityLabel(String(localized: "Show My Profile"))
        .accessibilityValue(nearby.profile.name)
        .help(String(localized: "Show My Profile"))
    }
}

struct MaxMusicProfileSheet: View {
    @ObservedObject var nearby: MusicNearby
    let height: CGFloat
    @Environment(\.dismiss) private var dismiss
    @State private var editsProfile = false
    @State private var showsFriends = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "MaxMusic Account"))
                .font(.system(size: 22, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 16)
                .padding(.top, 16)

            HStack(spacing: 16) {
                SoundShareAvatar(profile: nearby.profile, size: 66)
                VStack(alignment: .leading, spacing: 3) {
                    Text(nearby.profile.name).font(.title2.weight(.semibold)).lineLimit(1)
                    Text(String(localized: "Local Profile")).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 42)
            .padding(.bottom, 24)

            VStack(spacing: 0) {
                profileAction(String(localized: "Profile Details"), action: { editsProfile = true })
                Divider().padding(.leading, 14)
                profileAction(String(localized: "SoundShare Friends"), detail: nearby.friends.count.formatted(),
                              action: { showsFriends = true })
            }
            .background(.primary.opacity(0.055), in: .rect(cornerRadius: 9))
            .padding(.horizontal, 16)

            Text(String(localized: "SoundShare uses this name to identify you to nearby devices."))
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 18)
                .padding(.top, 18)

            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button(String(localized: "Done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .frame(width: 480, height: height)
        .background(MaxMusicPalette.backdrop)
        .tint(MaxMusicPalette.accent)
        .sheet(isPresented: $editsProfile) {
            SoundShareProfileEditor(profile: nearby.profile, save: nearby.updateProfile)
        }
        .sheet(isPresented: $showsFriends) {
            MaxMusicProfileFriends(nearby: nearby)
        }
        .onExitCommand { dismiss() }
    }

    private func profileAction(_ title: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Spacer()
                if let detail { Text(detail).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .frame(minHeight: 35)
            .contentShape(.rect)
        }
        .buttonStyle(ProfileButtonStyle())
    }
}

private struct MaxMusicProfileFriends: View {
    @ObservedObject var nearby: MusicNearby
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            Text(String(localized: "SoundShare Friends")).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if nearby.friends.isEmpty {
                ContentUnavailableView(String(localized: "No Saved Friends"), systemImage: "person.2",
                                       description: Text(String(localized: "Friends you add in SoundShare appear here.")))
            } else {
                List(nearby.friends) { friend in
                    HStack(spacing: 10) {
                        SoundShareAvatar(profile: friend.profile, size: 30)
                        Text(friend.profile.name).lineLimit(1)
                    }
                }
                .scrollContentBackground(.hidden)
            }
            HStack {
                Spacer()
                Button(String(localized: "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 400, height: 320)
        .onExitCommand { dismiss() }
    }
}

private struct ProfileButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.primary.opacity(configuration.isPressed ? 0.12 : (hovering ? 0.055 : 0)))
            .onHover { hovering = $0 }
    }
}
