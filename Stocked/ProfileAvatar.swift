// ProfileAvatar.swift — shared chef avatar (Build 295).
//
// Renders the user's chef avatar as either a user-supplied photo (cookingProfile.avatarPhotoData)
// or, when no photo is set, the chosen chef emoji (cookingProfile.avatarEmoji). The editable
// variant lets the user tap to switch the chef emoji skin tone or attach their own photo.
//
// Used by the drawer chef row and the Edit Profile screen so avatar handling lives in one place.

import SwiftUI
import PhotosUI

// MARK: - Read-only avatar (photo or emoji)
struct ProfileAvatarView: View {
    var size: CGFloat = 46
    @Environment(AppSession.self) private var session

    private var photoData: Data? { session.guestStore.cookingProfile.avatarPhotoData }

    var body: some View {
        ZStack {
            Circle()
                .fill(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.5))
            CachedLocalDataImage(
                data: photoData,
                maxDimension: max(size, 80),
                width: size,
                height: size,
                clip: .circle
            ) {
                Text(session.guestStore.cookingProfile.avatarEmoji)
                    .font(.stockedSystem(size: size * 0.62))
                    .frame(width: size, height: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

// MARK: - Editable avatar (tap to change skin tone or add a photo)
struct EditableProfileAvatar: View {
    var size: CGFloat = 96
    @Environment(AppSession.self) private var session
    @Environment(\.stockedMotion) private var motion

    @State private var showOptions = false
    @State private var showSkinTones = false
    @State private var photoItem: PhotosPickerItem? = nil
    @State private var showPhotoPicker = false
    @State private var photoError: String?

    // Same chef-emoji matrix used by onboarding: three styles, six skin tones each.
    private let chefGrid: [[String]] = [
        ["👨‍🍳","👨🏻‍🍳","👨🏼‍🍳","👨🏽‍🍳","👨🏾‍🍳","👨🏿‍🍳"],
        ["👩‍🍳","👩🏻‍🍳","👩🏼‍🍳","👩🏽‍🍳","👩🏾‍🍳","👩🏿‍🍳"],
        ["🧑‍🍳","🧑🏻‍🍳","🧑🏼‍🍳","🧑🏽‍🍳","🧑🏾‍🍳","🧑🏿‍🍳"],
    ]

    private var hasPhoto: Bool { session.guestStore.cookingProfile.avatarPhotoData != nil }

    var body: some View {
        VStack(spacing: 14) {
            Button {
                motion.animate(.selection, intent: .spatial) { showOptions.toggle() }
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    ProfileAvatarView(size: size)
                    // Small edit affordance.
                    ZStack {
                        Circle().fill(Color.stockedGold).frame(width: size * 0.30, height: size * 0.30)
                        Image(systemName: "pencil")
                            .font(.stockedSystem(size: size * 0.15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
            }.buttonStyle(.plain)

            if showOptions {
                VStack(spacing: 10) {
                    // Choice 1: switch chef emoji skin tone.
                    Button {
                        motion.animate(.selection, intent: .spatial) { showSkinTones.toggle() }
                    } label: {
                        optionRow(icon: "face.smiling", title: "Choose Chef Icon")
                    }.buttonStyle(.plain)

                    if showSkinTones {
                        VStack(spacing: 6) {
                            ForEach(chefGrid, id: \.self) { row in
                                HStack(spacing: 6) {
                                    ForEach(row, id: \.self) { e in
                                        Button {
                                            motion.animate(.selection, intent: .spatial) {
                                                var p = session.guestStore.cookingProfile
                                                photoItem = nil
                                                photoError = nil
                                                p.avatarEmoji = e
                                                p.avatarPhotoData = nil   // emoji choice clears any photo
                                                session.guestStore.cookingProfile = p
                                                showSkinTones = false
                                                showOptions = false
                                            }
                                        } label: {
                                            Text(e).scaledFont(28)
                                                .padding(5)
                                                .background(!hasPhoto && session.guestStore.cookingProfile.avatarEmoji == e
                                                            ? Color.stockedGold.opacity(0.2) : Color.clear)
                                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.6))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .transition(.scale(scale: 0.95).combined(with: .opacity))
                    }

                    // Choice 2: add / replace your own photo. Presented via the
                    // .photosPicker modifier instead of the PhotosPicker label initializer:
                    // that initializer's label closure is nonisolated in the current SDK, so
                    // returning the main-actor `optionRow` view from it fails to compile
                    // under Swift 6 default main-actor isolation. A plain Button label is
                    // main-actor and works everywhere else optionRow is used.
                    Button {
                        photoError = nil
                        showPhotoPicker = true
                    } label: {
                        optionRow(icon: "photo.on.rectangle", title: hasPhoto ? "Replace Photo" : "Add Your Own Photo")
                    }.buttonStyle(.plain)

                    if photoItem != nil {
                        ProgressView("Preparing photo").font(.caption)
                    } else if let photoError {
                        Label(photoError, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(session.themeTextColor)
                    }

                    // Remove photo (only when one is set), reverting to the chef emoji.
                    if hasPhoto {
                        Button {
                            motion.animate(.selection, intent: .spatial) {
                                photoItem = nil
                                photoError = nil
                                session.guestStore.cookingProfile.avatarPhotoData = nil
                                showOptions = false
                            }
                        } label: {
                            optionRow(icon: "trash", title: "Remove Photo", tint: .red)
                        }.buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: 280)
                .transition(.scale(scale: 0.95).combined(with: .opacity))
            }
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        .task(id: photoItem) { [selection = photoItem] in
            guard let selection, !Task.isCancelled, photoItem == selection else { return }
            photoError = nil
            defer {
                if !Task.isCancelled, photoItem == selection { photoItem = nil }
            }
            guard let data = try? await selection.loadTransferable(type: Data.self) else {
                if !Task.isCancelled, photoItem == selection {
                    photoError = "Couldn’t read that photo. Try another one."
                }
                return
            }
            guard !Task.isCancelled, photoItem == selection else { return }
            let worker = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled,
                      let img = ImageCache.downsample(data, maxDimension: 512)
                          ?? UIImage(data: data) else { return nil as Data? }
                return img.downscaledJPEG(maxDimension: 512, quality: 0.8)
            }
            let jpeg = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, photoItem == selection else { return }
            guard let jpeg else {
                photoError = "Couldn’t prepare that photo. Try another one."
                return
            }
            motion.animate(.selection, intent: .spatial) {
                session.guestStore.cookingProfile.avatarPhotoData = jpeg
                showOptions = false
                showSkinTones = false
            }
        }
    }

    private func optionRow(icon: String, title: String, tint: Color = .primary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .scaledFont(15)
                .foregroundStyle(tint == .primary ? Color.stockedAccentInk : tint)
                .frame(width: 22)
            Text(title)
                .scaledFont(14.5, weight: .medium)
                .foregroundStyle(tint == .primary ? session.themeTextColor : tint)
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Image downscaling helper (avoids storing huge photos in the profile)
private extension UIImage {
    nonisolated func downscaledJPEG(maxDimension: CGFloat, quality: CGFloat) -> Data? {
        let longest = max(size.width, size.height)
        let scale = longest > maxDimension ? maxDimension / longest : 1
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        let resized = renderer.image { _ in
            self.draw(in: CGRect(origin: .zero, size: newSize))
        }
        return resized.jpegData(compressionQuality: quality)
    }
}
