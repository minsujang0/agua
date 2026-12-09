import AppKit
import SwiftUI

// MARK: - 에이전트 버튼과 세션 패널(SessionDock 스타일)
// 데이터는 세션 위젯(SessionsWidget)이 읽어 둔 SessionDock 기록을 그대로 쓴다.
// 화면 구성은 SessionDock 카드를 따른다: 상태 점, 제목(처음 한 말), 폴더, 마지막 응답 두 줄, 시각, 백그라운드·대기 표시.

struct AgentButton: View {
    @ObservedObject var host = WidgetHost.shared
    @ObservedObject var inbox = AgentInbox.shared
    @ObservedObject var watch = SessionWatch.shared
    @State private var hover = false
    @State private var frame = CGRect.zero
    @State private var lift: CGFloat = 0

    var sessions: [ChatSession] {
        _ = host.revision
        return (host.widgets.first { $0 is SessionsWidget } as? SessionsWidget)?.sessions ?? []
    }

    var body: some View {
        let working = sessions.filter(\.working).count
        let queue = BarModel.shared.pillTheme ? SessionWatch.queue(inbox: inbox, sessions: sessions) : []
        Group {
            if let first = queue.first {
                // 결정 요청이나 답을 마친 세션이 있으면 동그라미가 옆으로 늘어나 그 자리에서 처리한다(LiveChips.swift)
                AgentAttentionPill(item: first, count: queue.count, glowing: working > 0,
                                   tapIcon: { AppDelegate.shared.toggleAgents(from: frame) },
                                   openInbox: { InboxPanelHost.toggle(from: frame) })
                    // 항목이 바뀌어도 같은 캡슐을 유지한다(접혔다 다시 펴지지 않고 폭만 바뀐다)
                    .transition(.opacity)
            } else if BarModel.shared.pillTheme {
                GlassCircleButton(symbol: "sparkles", symbolSize: 20, hover: hover, glowing: working > 0)
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(working > 0 ? Color(red: 0.45, green: 0.7, blue: 1.0) : Color.white.opacity(0.85))
                    .frame(width: 40, height: 40)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(hover ? 0.12 : 0)))
            }
        }
            .overlay(alignment: .topTrailing) {
                if working > 0, queue.isEmpty {
                    Text("\(working)").font(.system(size: 9, weight: .bold)).foregroundColor(.white)
                        .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                        .background(Capsule().fill(Color(red: 0.25, green: 0.55, blue: 1.0)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.6), lineWidth: 0.5))
                        .offset(x: BarModel.shared.pillTheme ? 2 : -1, y: BarModel.shared.pillTheme ? -2 : 2)
                }
            }
            .animation(.easeOut(duration: 0.15), value: queue.isEmpty)
            .offset(y: lift)
            // 작업하던 세션이 끝나거나 입력을 기다리게 되면 Dock 아이콘처럼 두 번 튄다. 평소엔 움직이지 않는다.
            .onChange(of: working) { old, new in if new < old { bounce() } }
            .contentShape(Rectangle())
            .background(GeometryReader { g in
                Color.clear.onAppear { frame = g.frame(in: .global) }
                    .onChange(of: g.frame(in: .global)) { _, f in frame = f }
            })
            .alwaysHover { hover = $0 }
            .onTapGesture { AppDelegate.shared.toggleAgents(from: frame) }
            .help("에이전트 세션 — 작업 중 \(working) · 전체 \(sessions.count)")
    }

    func bounce() {
        Task { @MainActor in
            for h in [CGFloat(-6), -3] {
                withAnimation(.easeOut(duration: 0.16)) { lift = h }
                try? await Task.sleep(for: .milliseconds(160))
                withAnimation(.interpolatingSpring(stiffness: 420, damping: 14)) { lift = 0 }
                try? await Task.sleep(for: .milliseconds(260))
            }
        }
    }
}

struct AgentPanel: View {
    @ObservedObject var host = WidgetHost.shared
    var close: () -> Void
    @State private var filter = 0          // 0 전체, 1 작업 중, 2 입력 대기
    @State private var source: String?     // 앱 경로(복제본 구분)

    var all: [ChatSession] {
        _ = host.revision
        return (host.widgets.first { $0 is SessionsWidget } as? SessionsWidget)?.sessions ?? []
    }

    var sources: [(path: String, count: Int)] {
        var c: [String: Int] = [:]
        for s in all where !s.app.isEmpty { c[s.app, default: 0] += 1 }
        return c.map { ($0.key, $0.value) }.sorted { $0.count > $1.count }
    }

    var shown: [ChatSession] {
        all.filter { s in
            (filter == 0 || (filter == 1) == s.working) && (source == nil || s.app == source)
        }
    }

    // 시작 메뉴와 같은 짜임: 투명 패널 위에 세션 목록 카드 한 장, 그 아래 유리 알약 줄(필터 · 앱별 동그란 버튼).
    var body: some View {
        let working = all.filter(\.working).count
        VStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("에이전트").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Text("최근 6시간").font(.system(size: 11)).foregroundStyle(.tertiary)
                    Spacer()
                    if !host.isOn("sessions") {
                        Text("세션 위젯이 꺼져 있음").font(.system(size: 11)).foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 8)
                if shown.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "moon.zzz").font(.system(size: 24)).foregroundStyle(.tertiary)
                        Text("해당하는 세션이 없습니다").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(shown.enumerated()), id: \.element.id) { i, s in SessionCard(session: s, close: close).staggerIn(i + 1) }
                        }
                    }
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.94), .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
                }
            }
            .padding(.top, 14).padding(.horizontal, 8).padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .glassCard(22)

            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    SegPill(title: "전체 \(all.count)", on: filter == 0) { filter = 0 }
                    SegPill(title: "작업 중 \(working)", on: filter == 1, dot: .blue) { filter = 1 }
                    SegPill(title: "대기 \(all.count - working)", on: filter == 2, dot: .orange) { filter = 2 }
                }
                .padding(.horizontal, 6)
                .frame(height: 48)
                .glassCard(24)
                Spacer(minLength: 0)
                ForEach(sources.prefix(3), id: \.path) { s in
                    Image(nsImage: BarModel.shared.icon(for: s.path)).resizable().frame(width: 24, height: 24)
                        .frame(width: 48, height: 48)
                        .background { if source == s.path { Circle().fill(Color.primary.opacity(0.16)) } }
                        .glassCard(24)
                        .opacity(source == nil || source == s.path ? 1 : 0.5)
                        .contentShape(Circle())
                        .onTapGesture { source = source == s.path ? nil : s.path }
                        .help(FileManager.default.displayName(atPath: s.path).replacingOccurrences(of: ".app", with: "") + " \(s.count)개")
                }
            }
        }
        .frame(width: 440, height: 620)
    }
}

struct SegPill: View {
    let title: String
    let on: Bool
    var dot: Color? = nil
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        HStack(spacing: 5) {
            if let dot { Circle().fill(dot).frame(width: 6, height: 6) }
            Text(title).font(.system(size: 11, weight: on ? .semibold : .regular))
        }
        .padding(.horizontal, 11).frame(height: 34)
        .foregroundStyle(on ? Color(nsColor: .windowBackgroundColor) : Color.primary)
        .background { if on { Capsule().fill(Color.primary.opacity(0.82)) } }
        .glassLens(hover && !on, corner: 17)
        .contentShape(Capsule())
        .alwaysHover { hover = $0 }
        .onTapGesture(perform: action)
    }
}

struct SessionCard: View {
    let session: ChatSession
    let close: () -> Void
    @State private var hover = false

    var detail: String { session.cleanReply }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                if !session.app.isEmpty {
                    Image(nsImage: BarModel.shared.icon(for: session.app)).resizable().frame(width: 28, height: 28)
                } else {
                    Image(systemName: "terminal").frame(width: 28, height: 28)
                }
                StateDot(working: session.working)
                    .padding(2).background(Circle().fill(.background)).offset(x: 3, y: 3)
            }
            .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(session.headline).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(relativeAge(session.updated)).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    if session.headline != session.project && !session.project.isEmpty {
                        Label(session.project, systemImage: "folder").labelStyle(.titleAndIcon)
                    }
                    Text(session.working ? "작업 중" : "입력 대기")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(session.working ? Color.blue : Color.orange)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill((session.working ? Color.blue : Color.orange).opacity(0.14)))
                    if session.background > 0 { Label("\(session.background)", systemImage: "gearshape.2") }
                    if session.queued > 0 { Label("\(session.queued)", systemImage: "tray.and.arrow.down") }
                }
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 12)).foregroundStyle(Color.primary.opacity(0.78)).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(11)
        // 시작 메뉴와 같은 말투: 평소엔 옅은 면 + 가는 선, 호버하면 또렷한 유리 렌즈. 작업 중 여부는 배지가 말하므로 파란 테두리는 두지 않는다.
        .glassLens(hover, corner: 14)
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .alwaysHover { hover = $0 }
        .onTapGesture {
            close()
            if !session.app.isEmpty || session.tool == "agy" { SessionsWidget.open(session, appPath: session.app) }
        }
        .contextMenu {
            Button("폴더 열기") { NSWorkspace.shared.open(URL(fileURLWithPath: session.cwd)) }
            Button("경로 복사") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(session.cwd, forType: .string)
            }
        }
    }
}

extension ChatSession {
    /// 마지막 응답에서 읽기 방해되는 표기를 걷어낸다: 태그(<cross-session-message …>), 마크다운 링크·강조, 줄바꿈
    var cleanReply: String {
        var t = title
        t = t.replacingOccurrences(of: #"<[^>]{1,300}>"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\[([^\]]+)\]\(?"#, with: "$1", options: .regularExpression)   // 잘린 링크 찌꺼기
        t = t.replacingOccurrences(of: #"\btoolu_\w+|\b[a-z0-9]{8,}\b(?=\s+toolu)"#, with: "", options: .regularExpression)
        for m in ["**", "`", "#"] { t = t.replacingOccurrences(of: m, with: "") }
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespaces)
    }

}
