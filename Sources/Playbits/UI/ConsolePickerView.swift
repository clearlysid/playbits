#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import SwiftUI

struct ConsolePickerView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var controllerManager: ControllerManager

    #if os(macOS)
    private static let backdropImage: NSImage? = {
        guard let url = PlaybitsResources.bundle.url(forResource: "backdrop", withExtension: "jpg") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    private static let logoImage: NSImage? = {
        guard let url = PlaybitsResources.bundle.url(forResource: "playbit_logo", withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()
    #elseif os(iOS)
    private static let backdropImage: UIImage? = {
        guard let url = PlaybitsResources.bundle.url(forResource: "backdrop", withExtension: "jpg") else {
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }()

    private static let logoImage: UIImage? = {
        guard let url = PlaybitsResources.bundle.url(forResource: "playbit_logo", withExtension: "png") else {
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }()
    #endif

    @ViewBuilder
    private var backdropSwiftUIImage: some View {
        #if os(macOS)
        if let img = Self.backdropImage {
            Image(nsImage: img).resizable()
        }
        #elseif os(iOS)
        if let img = Self.backdropImage {
            Image(uiImage: img).resizable()
        }
        #endif
    }

    @ViewBuilder
    private var logoSwiftUIImage: some View {
        #if os(macOS)
        if let img = Self.logoImage {
            Image(nsImage: img).resizable().interpolation(.high)
        }
        #elseif os(iOS)
        if let img = Self.logoImage {
            Image(uiImage: img).resizable().interpolation(.high)
        }
        #endif
    }

    var body: some View {
        ZStack {
            // Full-bleed GTA 6 backdrop with Xbox-style bottom vignette
            GeometryReader { geo in
                if Self.backdropImage != nil {
                    backdropSwiftUIImage
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    Color(red: 0.06, green: 0.07, blue: 0.10)
                }
            }
            .ignoresSafeArea()

            // Subtle top & strong bottom gradient so artwork shines up top and cards pop at the bottom
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.35), location: 0.0),
                    .init(color: .black.opacity(0.05), location: 0.30),
                    .init(color: .black.opacity(0.45), location: 0.62),
                    .init(color: .black.opacity(0.88), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                    .padding(.horizontal, 44)
                    .padding(.top, 30)

                Spacer(minLength: 0)

                contentArea
                    .padding(.bottom, 8)

                controllerLegendBar
                    .padding(.horizontal, 44)
                    .padding(.bottom, 22)
            }
        }
        .onAppear {
            Task { await appState.refreshConsoles() }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if appState.activeConsole == nil {
                Task { await appState.refreshConsoles(silent: true) }
            }
        }
        #elseif os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if appState.activeConsole == nil {
                Task { await appState.refreshConsoles(silent: true) }
            }
        }
        #endif
        .onKeyPress(.leftArrow) {
            appState.handleNavAction(.left)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            appState.handleNavAction(.right)
            return .handled
        }
        .onKeyPress(.return) {
            appState.handleNavAction(.confirm)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "rR")) { _ in
            appState.handleNavAction(.refresh)
            return .handled
        }
        .sheet(isPresented: $appState.showAddConsoleSheet) {
            AddConsoleSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showPairPlayStationSheet) {
            PairPlayStationSheet(appState: appState)
        }
        .sheet(isPresented: $appState.showPSNLoginSheet) {
            PSNLoginSheet(appState: appState)
        }
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 18) {
                if Self.logoImage != nil {
                    logoSwiftUIImage
                        .aspectRatio(contentMode: .fit)
                        .frame(height: 48)
                        .shadow(color: .black.opacity(0.22), radius: 4, y: 1)
                }

                Text("Stream games from yours or your friends' consoles or game subscriptions. Good luck, have fun!")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineSpacing(6)
                    .frame(maxWidth: 420, alignment: .leading)
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 1)
            }

            Spacer()
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        let consoles = appState.consoles
        if appState.isLoadingConsoles && consoles.isEmpty {
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text("Discovering consoles…")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
            }
            .padding(.horizontal, 44)
            .padding(.vertical, 40)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 22) {
                    ForEach(Array(consoles.enumerated()), id: \.element.id) { index, console in
                        ConsoleCardView(
                            console: console,
                            isFocused: index == appState.selectedIndex
                        )
                        .onTapGesture {
                            appState.selectedIndex = index
                            appState.connect(to: console)
                        }
                    }

                    AddConsoleCardView(isFocused: appState.selectedIndex == consoles.count)
                        .onTapGesture {
                            appState.selectedIndex = consoles.count
                            appState.showAddConsoleSheet = true
                        }
                }
                .padding(.horizontal, 44)
                .padding(.vertical, 28)
            }
            .scrollClipDisabled()
        }
    }

    private var controllerLegendBar: some View {
        HStack(spacing: 22) {
            legendItem(badge: "A", label: "Select")
            legendItem(badge: "← →", label: "Navigate")
            Spacer()
        }
    }

    private func legendItem(badge: String, label: String) -> some View {
        HStack(spacing: 7) {
            Text(badge)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Capsule().fill(.white.opacity(0.9)))
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
        }
    }
}

private struct ConsoleCardView: View {
    let console: StreamConsole
    let isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: console.platform.symbolName)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(11)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(console.platform.accentColor.gradient)
                    )

                Spacer()

                Circle()
                    .fill(console.isAwake ? Color.green : Color.white.opacity(0.3))
                    .frame(width: 9, height: 9)
                    .shadow(color: console.isAwake ? Color.green.opacity(0.75) : .clear, radius: 5)
            }

            Spacer()

            VStack(alignment: .leading, spacing: 3) {
                Text(console.name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(console.displayModel)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(20)
        .frame(width: 280, height: 168)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(isFocused ? 0.12 : 0.0))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isFocused ? Color.white.opacity(0.92) : Color.clear, lineWidth: 2.5)
        )
        .scaleEffect(isFocused ? 1.05 : 1.0)
        .shadow(color: isFocused ? .white.opacity(0.22) : .black.opacity(0.3), radius: isFocused ? 18 : 10, y: 8)
        .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isFocused)
    }
}

private struct AddConsoleCardView: View {
    let isFocused: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "plus")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(.white.opacity(isFocused ? 0.98 : 0.6))

            Text("Add Console")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(isFocused ? 0.98 : 0.65))
        }
        .frame(width: 280, height: 168)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(isFocused ? 0.45 : 0.25))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(isFocused ? 0.92 : 0.30),
                    style: StrokeStyle(lineWidth: isFocused ? 2.5 : 2, dash: isFocused ? [] : [7, 7])
                )
        )
        .scaleEffect(isFocused ? 1.05 : 1.0)
        .shadow(color: isFocused ? .white.opacity(0.20) : .clear, radius: 16, y: 6)
        .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isFocused)
    }
}
