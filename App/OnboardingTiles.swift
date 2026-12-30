import SwiftUI

struct OnboardingTiles: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 12) {
                FeatureTile(.files, height: 158)
                FeatureTile(.cloud, height: 147)
                FeatureTile(.automatic, height: 125)
            }
            VStack(spacing: 12) {
                FeatureTile(.versions, height: 206)
                FeatureTile(.exclusions, height: 236)
            }
        }
    }
}

private struct FeatureTile: View {
    enum Feature: Int {
        case files, versions, cloud, exclusions, automatic

        var title: LocalizedStringKey {
            switch self {
            case .files: "Normal files"
            case .versions: "Earlier versions"
            case .cloud: "Files in iCloud"
            case .exclusions: "Skips what you can rebuild"
            case .automatic: "Runs by itself"
            }
        }

        var description: LocalizedStringKey {
            switch self {
            case .files: "Open the files and folders in your backup in Finder."
            case .versions: "Go back to an earlier version of a file."
            case .cloud: "Glider downloads files from iCloud, copies them and frees the space again."
            case .exclusions: "Glider can leave out build output and dependencies."
            case .automatic: "Glider can start a backup when you connect a drive."
            }
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = 0
    @State private var replay = 0

    let feature: Feature
    let height: CGFloat

    init(_ feature: Feature, height: CGFloat) { (self.feature, self.height) = (feature, height) }

    private var step: Int { reduceMotion ? 3 : phase }
    private var blue: Color { OnboardingInk.blue }
    private var orange: Color { OnboardingInk.orange }
    private var panel: Color { Color(red: 10 / 255, green: 24 / 255, blue: 34 / 255) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            picture
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
            Text(feature.title)
                .font(.system(size: 13, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 13)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: height)
        .background(OnboardingInk.surface, in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(blue.opacity(0.13))
        }
        .onHover { hovering in
            if hovering, !reduceMotion { replay += 1 }
        }
        .task(id: replay) { await play() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(feature.title))
        .accessibilityValue(Text(feature.description))
    }

    @ViewBuilder private var picture: some View {
        switch feature {
        case .files: files
        case .versions: versions
        case .cloud: cloud
        case .exclusions: exclusions
        case .automatic: automatic
        }
    }

    private func play() async {
        guard !reduceMotion else { return }
        phase = 0
        do {
            if replay == 0 { try await Task.sleep(for: .milliseconds(130 + feature.rawValue * 110)) }
            for next in 1...3 {
                try Task.checkCancellation()
                withAnimation(.easeOut(duration: 0.28)) { phase = next }
                if next < 3 { try await Task.sleep(for: .milliseconds(290)) }
            }
        } catch { return }
    }

    private var files: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "chevron.left").foregroundStyle(blue.opacity(0.5))
                Image(systemName: "chevron.right").foregroundStyle(blue.opacity(0.22))
                Text("Backup").fontWeight(.semibold)
                Spacer()
                Image(systemName: "list.bullet").foregroundStyle(blue)
            }
            .font(.system(size: 9))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(blue.opacity(0.07))
            VStack(spacing: 1) {
                arriving(file("Documents", symbol: "folder.fill"), at: 1)
                arriving(file(verbatim: "Field Notes.pdf", symbol: "doc.text.fill", color: orange), at: 2)
                arriving(file(verbatim: "IMG_0428.HEIC", symbol: "photo.fill"), at: 3)
            }
            .padding(4)
        }
        .frame(maxWidth: 202)
        .background(panel, in: .rect(cornerRadius: 7))
        .clipShape(.rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(blue.opacity(0.16)) }
    }

    private var versions: some View {
        ZStack(alignment: .topLeading) {
            version("Last Month", offset: 0)
            version("Last Week", offset: 1)
            version("Today", offset: 2)
        }
        .frame(width: 202, height: 137, alignment: .topLeading)
    }

    private func version(_ date: LocalizedStringKey, offset: Int) -> some View {
        let front = offset == 2
        return HStack(spacing: 9) {
            Image(systemName: "doc.text.fill")
                .font(.system(size: 19))
                .foregroundStyle(front ? orange : blue.opacity(0.68))
            VStack(alignment: .leading, spacing: 3) {
                Text(date)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(front ? orange : OnboardingInk.secondary)
                if front {
                    Text(verbatim: "Field Notes.pdf")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            Spacer(minLength: 0)
            if front {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 13))
                    .foregroundStyle(blue)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 166, height: front ? 52 : 42)
        .background(front ? Color(red: 25 / 255, green: 48 / 255, blue: 62 / 255) : panel, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(blue.opacity(front ? 0.23 : 0.15)) }
        .opacity(step > offset ? 1 : 0)
        .offset(x: CGFloat(2 - offset) * 18, y: CGFloat(offset) * 37 + (step > offset ? 0 : -7))
    }

    private var cloud: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 0) {
                cloudStop("iCloud", symbol: "cloud.fill", ink: blue)
                transferArrow(lit: step == 1)
                cloudStop("Mac", symbol: step == 3 ? "doc.badge.arrow.up" : "doc.fill", ink: step == 1 ? orange : blue)
                transferArrow(lit: step == 2)
                cloudStop("Backup", symbol: step == 3 ? "checkmark.circle.fill" : "externaldrive.fill", ink: step == 3 ? orange : blue)
            }
            Label("Space freed", systemImage: "internaldrive")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(OnboardingInk.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(panel, in: .capsule)
                .opacity(step == 3 ? 1 : 0)
        }
    }

    private func cloudStop(_ title: LocalizedStringKey, symbol: String, ink: Color) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ink)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 37, height: 34)
                .background(panel, in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(blue.opacity(0.15)) }
            Text(title).font(.system(size: 10, weight: .medium))
                .foregroundStyle(OnboardingInk.secondary)
        }
        .frame(width: 47)
    }

    private func transferArrow(lit: Bool) -> some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(lit ? orange : blue.opacity(0.5))
            .frame(width: 22, height: 34)
    }

    private var exclusions: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(spacing: 2) {
                file(verbatim: "Sources", symbol: "folder.fill")
                file(verbatim: "README.md", symbol: "doc.plaintext")
                if step < 2 { dropping("node_modules") }
                if step < 3 { dropping("DerivedData") }
            }
            .padding(5)
            .background(panel, in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(blue.opacity(0.15)) }
            VStack(alignment: .leading, spacing: 5) {
                arriving(excluded("node_modules"), at: 2)
                arriving(excluded("DerivedData"), at: 3)
            }
        }
        .frame(width: 183)
        .padding(.bottom, 10)
    }

    private func dropping(_ name: String) -> some View {
        file(verbatim: name, symbol: "folder", color: OnboardingInk.secondary)
            .transition(.offset(y: 12).combined(with: .opacity))
    }

    private func excluded(_ name: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "minus.circle").foregroundStyle(orange)
            Text(verbatim: name).strikethrough().foregroundStyle(OnboardingInk.secondary)
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .padding(.vertical, 5)
        .padding(.horizontal, 7)
        .background(blue.opacity(0.07), in: .rect(cornerRadius: 5))
    }

    private var automatic: some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 23))
                .foregroundStyle(blue)
                .opacity(step > 0 ? 1 : 0.35)
                .offset(x: step > 0 ? 0 : -6)
                .frame(width: 42, height: 41)
                .background(panel, in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(blue.opacity(0.15)) }
            Image(systemName: "arrow.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(blue.opacity(step > 1 ? 0.65 : 0.24))
            VStack(alignment: .leading, spacing: 6) {
                Text("Backing up…")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(OnboardingInk.secondary)
                Capsule()
                    .fill(blue.opacity(0.13))
                    .overlay(alignment: .leading) {
                        Capsule().fill(orange)
                            .frame(width: step == 3 ? 55 : step == 2 ? 10 : 0)
                    }
                    .frame(height: 3)
            }
            .padding(8)
            .frame(width: 108)
            .background(panel, in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(blue.opacity(0.15)) }
        }
    }

    private func file(_ name: LocalizedStringKey, symbol: String) -> some View {
        file(Text(name), symbol: symbol, color: blue)
    }

    private func file(verbatim name: String, symbol: String, color: Color? = nil) -> some View {
        file(Text(verbatim: name), symbol: symbol, color: color ?? blue)
    }

    private func file(_ name: Text, symbol: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).frame(width: 12).foregroundStyle(color)
            name.foregroundStyle(Color.white.opacity(0.88))
            Spacer(minLength: 0)
        }
        .font(.system(size: 10, weight: .medium))
        .padding(.horizontal, 5)
        .frame(height: 20)
        .background(blue.opacity(0.05), in: .rect(cornerRadius: 3))
    }

    private func arriving<Content: View>(_ view: Content, at stage: Int) -> some View {
        view.opacity(step >= stage ? 1 : 0)
            .offset(y: step >= stage ? 0 : 6)
    }
}
