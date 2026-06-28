import SwiftUI

// MARK: - Log model

@MainActor
final class TestLog: ObservableObject {
    @Published var lines: [String] = []
    @Published var isRunning = false

    func append(_ line: String) { lines.append(line) }
    func clear() { lines.removeAll() }
    var text: String { lines.joined(separator: "\n") }
}

// MARK: - Root view

struct ContentView: View {
    @StateObject private var log = TestLog()

    var body: some View {
        VStack(spacing: 0) {
            header
            SelectableLogView(text: log.text)
            controls
        }
        .ignoresSafeArea(edges: .bottom)
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 3) {
            Text("Thread Pool Starvation Demo")
                .font(.headline)
            Text("CPU cores: \(ProcessInfo.processInfo.activeProcessorCount)  •  \(tasksPerActor * 2) tasks  •  \(blockingDurationMs)ms blocking each")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Starvation monitor fires if cooperative pool is delayed >20ms")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 10)
        .padding(.horizontal)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                testButton(
                    title: "Test 1",
                    subtitle: "Block in async",
                    icon: "exclamationmark.triangle.fill",
                    tint: .red
                ) { startTest1() }

                testButton(
                    title: "Test 2",
                    subtitle: "Block on Queue",
                    icon: "checkmark.circle.fill",
                    tint: .green
                ) { startTest2() }
            }

            HStack {
                Button("Clear") { log.clear() }
                    .buttonStyle(.bordered)

                Spacer()

                if log.isRunning {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.8)
                        Text("Running…").font(.caption).foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button("Copy All") {
                    UIPasteboard.general.string = log.text
                }
                .buttonStyle(.bordered)
                .disabled(log.lines.isEmpty)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .background(.bar)
    }

    @ViewBuilder
    private func testButton(
        title: String,
        subtitle: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Label(title, systemImage: icon).font(.headline)
                Text(subtitle).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint)
        .disabled(log.isRunning)
    }

    // MARK: Actions

    private func startTest1() {
        let log = log
        log.isRunning = true
        runTest1(
            emit: { msg in Task { @MainActor in log.append(msg) } },
            onDone: { Task { @MainActor in log.isRunning = false } }
        )
    }

    private func startTest2() {
        let log = log
        log.isRunning = true
        runTest2(
            emit: { msg in Task { @MainActor in log.append(msg) } },
            onDone: { Task { @MainActor in log.isRunning = false } }
        )
    }
}

// MARK: - Selectable scrolling log

/// UITextView wrapper: selectable, copyable, auto-scrolls to bottom on update.
struct SelectableLogView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        guard tv.text != text else { return }
        tv.text = text
        // Scroll to bottom after layout pass
        DispatchQueue.main.async {
            let overflow = tv.contentSize.height - tv.bounds.height
            if overflow > 0 {
                tv.setContentOffset(CGPoint(x: 0, y: overflow), animated: false)
            }
        }
    }
}
