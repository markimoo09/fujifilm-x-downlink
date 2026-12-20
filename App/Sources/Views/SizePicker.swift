import SwiftUI

/// Original or smaller: the size the next transfer asks the camera for, beside the Transfer
/// button. A glass capsule naming the choice; tapping it opens both with what each costs.
/// Not shown on the Camera Wi-Fi menu connection, where the camera has no size switch.
struct SizePicker: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @AppStorage("downlink.preferredModel") private var preferredModel = "x-m5"

    var body: some View {
        if connection.cameraResizes { menu }
    }

    @ViewBuilder private var menu: some View {
        let size = connection.transferSize
        let camera = connection.modelName(preferred: preferredModel)
        let choice = transferSizeBinding(connection, library)
        Menu {
            Section(TransferSize.alwaysOriginalNote) {
                ForEach(TransferSize.allCases) { option in
                    // A toggle so the menu ticks the current choice; two texts give it a subtitle.
                    Toggle(isOn: Binding(get: { choice.wrappedValue == option },
                                         set: { if $0 { choice.wrappedValue = option } })) {
                        Text(option.title)
                        Text(TransferSize.detail(option, camera: camera))
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(size.title)
                    .font(.system(size: 14, weight: .semibold))
                    .contentTransition(.opacity)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(0.5)
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 16)
            .frame(height: 44)
            .glass(in: Capsule(), interactive: true)
            .contentShape(Capsule())
            .shadow(color: .black.opacity(0.35), radius: 14, y: 5)
        }
        .menuOrder(.fixed)
        .sensoryFeedback(.selection, trigger: size)
        .accessibilityLabel("Photo size")
        .accessibilityValue(size.title)
        .accessibilityHint("Choose the original files, or smaller copies that transfer faster")
    }
}

/// The same choice in Settings, with the facts behind it.
struct SizeSettingsSection: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(CameraLibrary.self) private var library
    @AppStorage("downlink.preferredModel") private var preferredModel = "x-m5"

    var body: some View {
        let camera = connection.modelName(preferred: preferredModel)
        Section {
            Picker("Photo size", selection: transferSizeBinding(connection, library)) {
                ForEach(TransferSize.allCases) { option in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.title)
                        Text(TransferSize.detail(option, camera: camera))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: {
            Text("Photo size")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = "Smaller asks the camera for a copy made for phones. On the X-M5 that's half the width and "
            + "height, with the capture time and film simulation kept: more pixels than an iPhone screen, but "
            + "choose Original to crop, edit or print. \(TransferSize.alwaysOriginalNote)"
        if !connection.cameraResizes {
            text += " With the Camera Wi-Fi menu connection, every photo comes at full size."
        }
        return text + " RAW files that Photos can't open are saved to Files → Downlink → RAW."
    }
}

/// Bottom corner of a photo that's on this iPhone already: the phone, and SMALL when only
/// the camera's smaller copy is here (so it can still be sent as the original). Short and
/// not expanded, so it fits beside five stars on the narrowest cells.
struct OnIPhoneBadge: View {
    let copy: TransferSize

    var body: some View {
        HStack(spacing: 4) {
            if copy == .smaller {
                Text("SMALL")
                    .font(.system(size: 8, weight: .bold))
                    .tracking(0.4)
            }
            Image(systemName: "iphone")
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(.white.opacity(0.85))
        .shadow(color: .black.opacity(0.7), radius: 1.5, y: 0.5)
        .allowsHitTesting(false)
    }
}

/// Changing the size also changes which photos count as on this iPhone already (a smaller
/// copy doesn't stand in for an original), so the grid is re-checked straight away.
@MainActor
private func transferSizeBinding(_ connection: ConnectionManager, _ library: CameraLibrary) -> Binding<TransferSize> {
    Binding(
        get: { connection.transferSize },
        set: { size in
            guard size != connection.transferSize else { return }
            connection.transferSize = size
            library.refreshTransferredFlags()
        })
}
