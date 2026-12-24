import SwiftUI

/// Batches tab (2026-10-12): ONE LIST for all background work, for any
/// person. Stopping is always safe: what's finished stays, and the rest
/// resumes next time.
struct BatchesScreen: View {
    @ObservedObject var batches: BatchCenter
    let currentPersonPK: Int64
    var relitProgress: (pk: Int64, total: Int, done: Int, bw: Int, target: String, recipe: String)?
    var relitPersonName: String?
    let onOpen: (BatchJob) -> Void

    var body: some View {
        let active = batches.activeJobs
        let finished = batches.jobs.filter { !$0.isActive }
        if batches.jobs.isEmpty && relitProgress == nil {
            Text("Nothing is running.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !active.isEmpty || relitProgress != nil {
                        Text("Running").font(.headline)
                        ForEach(active) { row($0) }
                        if let p = relitProgress {
                            BatchRow(
                                title: "Relighting faces (\(p.target))",
                                person: relitPersonName ?? "Unknown person",
                                detail: p.done < p.total
                                    ? "\(p.done.formatted()) of \(p.total.formatted())" : "Finishing up",
                                state: .running(p.done < p.total
                                    ? Double(p.done) / Double(p.total) : nil))
                        }
                    }
                    if !finished.isEmpty {
                        Text("Finished").font(.headline).padding(.top, active.isEmpty ? 0 : 10)
                        ForEach(finished) { row($0) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func row(_ job: BatchJob) -> some View {
        JobRow(
            job: job,
            onStop: { batches.cancel(job) },
            onOpen: job.personPK != currentPersonPK ? { onOpen(job) } : nil)
    }
}

/// Watches its job directly, so other people's progress moves too.
private struct JobRow: View {
    @ObservedObject var job: BatchJob
    let onStop: () -> Void
    let onOpen: (() -> Void)?

    var body: some View {
        BatchRow(
            title: job.kind.activity,
            person: job.person.displayName,
            detail: job.stageText.prefix(1).uppercased() + job.stageText.dropFirst(),
            state: state,
            onStop: job.isActive ? onStop : nil,
            onOpen: onOpen)
            .help(job.progressText)
    }

    private var state: BatchRow.Status {
        switch job.phase {
        case .waiting: return .waiting
        case .running: return .running(job.stageFraction)
        case .done: return .done
        case .failed: return .failed
        case .cancelled: return .stopped
        }
    }
}

struct BatchRow: View {
    enum Status: Equatable {
        case waiting
        /// Progress 0...1; nil while the end isn't known.
        case running(Double?)
        case done, failed, stopped
    }

    let title: String
    let person: String
    let detail: String
    let state: Status
    var onStop: (() -> Void)?
    var onOpen: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            icon.font(.title3).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title).fontWeight(.semibold)
                    Text(person).foregroundStyle(.secondary)
                }
                if case .running(let fraction) = state {
                    // A full bar over unfinished work reads as stuck: once the
                    // count is done, the bar moves without claiming an amount.
                    if let fraction {
                        ProgressView(value: min(1, max(0, fraction)))
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                Text(detail)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(state == .failed ? Color.red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let onOpen {
                Button("Open", action: onOpen).help("Go to \(person). This keeps running.")
            }
            if let onStop {
                Button("Stop", action: onStop)
                    .help("What's finished is kept; the rest resumes next time.")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }

    @ViewBuilder private var icon: some View {
        switch state {
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
        case .running: Image(systemName: "gearshape").foregroundStyle(Color.accentColor)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .stopped: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
}
