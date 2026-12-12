import AppKit
import SwiftUI

struct ImportRecipeButton: View {
    @ObservedObject var coordinator: InferenceTaskCoordinator
    let kind: TaskKind
    let path: String
    @State private var preview: Preview?
    @State private var problem: String?

    private struct Preview: Identifiable {
        let id = UUID()
        let path: String
        let recipe: TaskRecipe
        let json: String
        let classification: ClassificationDraft
        let music: MusicTaskDraft
    }

    var body: some View {
        Button("Review copied recipe…") {
            do {
                guard let data = NSPasteboard.general.string(forType: .string)?.data(using: .utf8) else {
                    throw TaskRecipeError.unsupported
                }
                let recipe = try TaskRecipe.decode(data, kind: kind, modelPath: path)
                problem = nil
                preview = Preview(path: path, recipe: recipe, json: String(decoding: try recipe.encoded(), as: UTF8.self),
                    classification: coordinator.classificationDraft, music: coordinator.musicDraft)
            } catch { problem = error.localizedDescription }
        }
        .disabled(coordinator.busy)
        .sheet(item: $preview) { item in
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                Text(item.recipe.kind == .classification ? "Replace classification draft?" : "Replace music draft?").font(WorkbenchTypography.section)
                Text(item.path).textSelection(.enabled)
                Text("Review every input below. You can edit the draft before starting a new task. Ratings and previous results stay with the original task.")
                ScrollView {
                    Text(verbatim: item.json).font(WorkbenchTypography.value).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button("Cancel") { preview = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Replace draft") {
                        do {
                            guard item.path == path, item.recipe.kind == kind,
                                  kind == .classification ? item.classification == coordinator.classificationDraft :
                                    item.music == coordinator.musicDraft else { throw TaskRecipeError.changed }
                            try coordinator.stageRecipe(item.recipe, modelPath: path)
                        } catch { problem = error.localizedDescription }
                        preview = nil
                    }.disabled(coordinator.busy).buttonStyle(.workbenchPrimary)
                }
            }.padding(WorkbenchSpacing.pageInset).frame(width: WorkbenchSize.Use.reviewWidth, height: WorkbenchSize.Use.reviewHeight)
        }
        if let problem { Text(problem).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning) }
    }
}

struct TaskRecipePanel: View {
    let task: TaskRecord
    @ObservedObject var coordinator: InferenceTaskCoordinator
    @Environment(\.scenePhase) private var phase
    @State private var expanded = false
    @State private var input: TaskReviewInput?
    @State private var saved: TaskReview?
    @State private var question = ""
    @State private var expected = ""
    @State private var rating = 0
    @State private var busy = false
    @State private var message: String?
    @State private var refresh = UUID()
    private let store = TaskReviewStore()

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                if let input {
                    controls(input)
                } else if message == nil { ProgressView("Checking task files…") }
                if let message { Text(message).font(WorkbenchTypography.secondary).textSelection(.enabled) }
                Button("Recheck saved review") { refresh = UUID() }.disabled(busy)
            }.padding(.vertical, WorkbenchSpacing.xs)
        } label: {
            Text(task.kind == .musicGeneration ? "Listening review and recipe" : "Check a decision and copy recipe")
                .font(WorkbenchTypography.emphasis)
        }
        .onChange(of: expanded) { _, open in
            if !open { input = nil; saved = nil; message = nil }
        }
        .task(id: Load(expanded: expanded, phase: phase, refresh: refresh, task: task)) {
            guard expanded, phase == .active, !busy else { return }
            await read()
        }
    }

    private struct Load: Equatable {
        let expanded: Bool
        let phase: ScenePhase
        let refresh: UUID
        let task: TaskRecord
    }

    private func controls(_ input: TaskReviewInput) -> some View {
        let isMusic = task.kind == .musicGeneration
        let review = TaskReview(evidence: input.evidence, question: isMusic ? nil : question,
                                expected: isMusic ? nil : expected, rating: isMusic ? rating : nil)
        let recipe = TaskRecipe(input.request, question: review.question, expected: review.expected)
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if isMusic {
                Text("Play the WAV below. How well does it match the description?")
                Text(input.request.parameters["caption"]?.stringValue ?? "").textSelection(.enabled)
                Picker("Your score", selection: $rating) {
                    Text("Unrated").tag(0)
                    ForEach(1...5, id: \.self) { Text("\($0) of 5").tag($0) }
                }
                Text("1 · unrelated     3 · partial match     5 · close match").font(WorkbenchTypography.metadata)
            } else {
                Picker("Decision", selection: Binding(get: { question }, set: { next in
                    question = next
                    expected = saved?.question == next ? saved?.expected ?? "" : ""
                })) {
                    ForEach(input.decisions.keys.sorted(), id: \.self) { Text($0).tag($0) }
                }
                Picker("Expected", selection: $expected) {
                    Text("Choose a label").tag("")
                    ForEach(recipe.choices[question] ?? [], id: \.self) { Text($0).tag($0) }
                }
            }
            if let verdict = try? input.verdict(review) {
                Text((review == saved ? "Saved · " : "Preview · ") + verdict).font(WorkbenchTypography.emphasis)
            }
            Button(saved == nil ? "Save review" : "Update review") {
                act(input, review: review, recipe: nil)
            }.disabled(saved == review || (try? input.verdict(review)) == nil)
            DisclosureGroup("Recipe inputs") {
                if let bytes = try? recipe.encoded() {
                    ScrollView {
                        Text(verbatim: String(decoding: bytes, as: UTF8.self)).font(WorkbenchTypography.value)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: WorkbenchSize.Use.previewHeight)
                }
                Text("Copy includes these inputs and any expected label. The model path, task ID, result and rating stay local.")
                    .font(WorkbenchTypography.secondary)
                Button("Copy recipe JSON") {
                    act(input, review: review, recipe: recipe)
                }.disabled(!isMusic && (try? input.verdict(review)) == nil)
            }
            DisclosureGroup("Checked files") {
                VStack(alignment: .leading) {
                    Text("Task · \(task.id)")
                    Text("Request · \(input.evidence.requestHash)")
                    Text("Result · \(input.evidence.resultHash)")
                    if let audio = input.evidence.audioHash { Text("WAV · \(audio)") }
                }.textSelection(.enabled).font(WorkbenchTypography.metadata)
            }
        }.disabled(busy)
    }

    private func read() async {
        input = nil
        saved = nil
        message = nil
        do {
            let current = try await coordinator.reviewInput(for: task)
            let previous = try await store.load(for: current)
            try Task.checkCancellation()
            let imported = coordinator.importedClassification
            let match = imported?.parameters == current.request.parameters ? imported : nil
            question = previous?.question ?? match?.question ?? current.decisions.keys.sorted().first ?? ""
            expected = previous?.expected ?? match?.expected ?? ""
            rating = previous?.rating ?? 0
            saved = previous
            input = current
        } catch { if !Task.isCancelled { message = AppHost.render(error) } }
    }

    private func act(_ shown: TaskReviewInput, review: TaskReview, recipe: TaskRecipe?) {
        guard !busy else { return }
        busy = true
        message = nil
        let previous = saved
        Task {
            defer { busy = false; if expanded && input == nil && message == nil { refresh = UUID() } }
            do {
                guard try await coordinator.reviewInput(for: task) == shown, expanded, input == shown,
                      phase == .active else { throw TaskRecipeError.changed }
                if let recipe {
                    _ = try recipe.request(task.modelPath)
                    let data = try recipe.encoded()
                    NSPasteboard.general.clearContents()
                    guard NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string) else {
                        throw TaskArtifactVerificationError.unavailable
                    }
                    message = "Copied recipe."
                } else {
                    try await store.save(review, for: shown, replacing: previous)
                    saved = review
                }
            } catch { input = nil; message = AppHost.render(error) }
        }
    }
}
