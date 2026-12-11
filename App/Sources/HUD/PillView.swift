// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import SwiftUI

/// Floating dictation pill — compact 38pt capsule shown only while dictating or
/// displaying transient feedback.
struct PillView: View {
    @ObservedObject var model: PillModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let pillHeight: CGFloat = 38

    var body: some View {
        content
            .animation(spatial, value: model.state)
            .accessibilityElement(children: hasInteractiveControls ? .contain : .ignore)
            .accessibilityLabel(accessibilityDescription)
    }

    private var hasInteractiveControls: Bool {
        if case .listening(locked: true) = model.state { return true }
        return false
    }

    private var spatial: Animation {
        reduceMotion ? .linear(duration: 0.15) : JotMotion.expressiveDefaultSpatial
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .hidden:
            EmptyView()

        case .listening(let locked):
            pillSurface(width: model.partial.isEmpty ? (locked ? 224 : 160) : 540) {
                HStack(spacing: JotUI.Spacing.xs) {
                    if locked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        Text(timerText)
                            .font(JotUI.TypeScale.numeric())
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    } else if model.elapsed >= 10 {
                        Text(timerText)
                            .font(JotUI.TypeScale.numeric())
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                    }
                    WaveformView(level: model.level, processing: false)
                    if !model.partial.isEmpty {
                        livePartialText
                    }
                    if locked {
                        stopButton
                    }
                }
            }

        case .processing:
            if model.partial.isEmpty {
                pillSurface(width: model.slow ? 196 : 108) {
                    HStack(spacing: JotUI.Spacing.xs) {
                        WaveformView(level: 0, processing: true)
                        if model.slow {
                            Text("Still working…")
                                .font(JotUI.TypeScale.label())
                                .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                                .transition(.opacity)
                        }
                    }
                }
            } else {
                pillSurface(width: 540) {
                    HStack(spacing: JotUI.Spacing.xs) {
                        WaveformView(level: 0, processing: true)
                        livePartialText
                    }
                }
            }

        case .success(let words):
            successBadge(words: words)

        case .notice(let message):
            pillSurface(width: nil) {
                Text(message)
                    .font(JotUI.TypeScale.label())
                    .foregroundStyle(JotUI.Colors.onSurface)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

        case .error(let message):
            errorChip(message: message)
        }
    }

    // MARK: - Pieces

    private var livePartialText: some View {
        Text(model.partial)
            .font(JotUI.TypeScale.body())
            .foregroundStyle(JotUI.Colors.onSurface)
            .lineLimit(1)
            .truncationMode(.head) // newest spoken words stay visible
            .frame(maxWidth: .infinity, alignment: .trailing)
            .animation(nil, value: model.partial)
            .accessibilityHidden(true)
    }

    private func pillSurface<Content: View>(
        width: CGFloat?,
        tint: Color? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, JotUI.Spacing.s)
            .frame(width: width, height: Self.pillHeight)
            .frame(maxWidth: width == nil ? 560 : nil)
            .clipShape(Capsule())
            .gtGlassCapsule(tint: tint)
    }

    private var stopButton: some View {
        Button {
            NotificationCenter.default.post(name: .pillStopTapped, object: nil)
        } label: {
            ZStack {
                Circle().fill(JotUI.Colors.primary)
                RoundedRectangle(cornerRadius: 2)
                    .fill(JotUI.Colors.onPrimary)
                    .frame(width: 8, height: 8)
            }
            .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop dictation and insert text")
    }

    private func successBadge(words: Int?) -> some View {
        VStack(spacing: JotUI.Spacing.xxs) {
            CheckmarkShape()
                .trim(from: 0, to: 1)
                .stroke(JotUI.Colors.success, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                .frame(width: 16, height: 16)
                .frame(width: Self.pillHeight, height: Self.pillHeight)
                .gtGlassCircle()
            if let words, words > 20 {
                Text("\(words) words")
                    .font(JotUI.TypeScale.labelSmall())
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }
        }
        .transition(.scale(scale: 0.6).combined(with: .opacity))
    }

    private func errorChip(message: String) -> some View {
        HStack(spacing: JotUI.Spacing.xs) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(JotUI.Colors.onErrorContainer)
            Text(message)
                .font(JotUI.TypeScale.label())
                .foregroundStyle(JotUI.Colors.onErrorContainer)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, JotUI.Spacing.s)
        .frame(height: Self.pillHeight)
        .frame(maxWidth: 560)
        .gtGlassCapsule(tint: JotUI.Colors.errorContainer)
        .modifier(ShakeEffect(shakes: reduceMotion ? 0 : 3))
    }

    private var timerText: String {
        let seconds = Int(model.elapsed)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var accessibilityDescription: String {
        switch model.state {
        case .hidden: return "Jot — ready"
        case .listening(true): return "Listening — hands-free locked"
        case .listening(false): return "Listening"
        case .processing: return "Processing"
        case .success(let words): return "Inserted\(words.map { " \($0) words" } ?? "")"
        case .notice(let message): return message
        case .error(let message): return "Error — \(message)"
        }
    }
}

// MARK: - Glass surface (macOS 26+) with Material fallback

extension View {
    /// Borderless capsule surface: Liquid Glass on macOS 26+, surface+shadow before.
    @ViewBuilder
    func gtGlassCapsule(tint: Color? = nil) -> some View {
        if #available(macOS 26.0, *) {
            if let tint {
                self.glassEffect(.regular.tint(tint.opacity(0.85)), in: .capsule)
            } else {
                self.glassEffect(.regular, in: .capsule)
            }
        } else {
            self.background(
                Capsule()
                    .fill(tint ?? JotUI.Colors.surface)
                    .shadow(color: .black.opacity(0.20), radius: 12, y: 2)
            )
        }
    }

    @ViewBuilder
    func gtGlassCircle() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: .circle)
        } else {
            self.background(
                Circle()
                    .fill(JotUI.Colors.surface)
                    .shadow(color: .black.opacity(0.20), radius: 12, y: 2)
            )
        }
    }
}

// MARK: - Effects

private struct ShakeEffect: ViewModifier {
    var shakes: Int
    @State private var animating = false

    func body(content: Content) -> some View {
        content
            .offset(x: animating ? 0 : 0)
            .modifier(ShakeGeometry(travel: 4, shakes: CGFloat(shakes), progress: animating ? 1 : 0))
            .onAppear {
                withAnimation(.timingCurve(0.36, 0.07, 0.19, 0.97, duration: 0.25)) {
                    animating = true
                }
            }
    }
}

private struct ShakeGeometry: GeometryEffect {
    var travel: CGFloat
    var shakes: CGFloat
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(
            translationX: travel * sin(progress * .pi * shakes * 2), y: 0
        ))
    }
}

private struct CheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.05, y: rect.midY + rect.height * 0.1))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.maxY - rect.height * 0.12))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.02, y: rect.minY + rect.height * 0.15))
        return path
    }
}

extension Notification.Name {
    static let pillStopTapped = Notification.Name("com.ulfschulze.jot.pill.stop")
}
