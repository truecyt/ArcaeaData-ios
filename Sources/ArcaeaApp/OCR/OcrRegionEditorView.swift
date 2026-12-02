import ArcaeaCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct OcrFlowHost: View {
    @ObservedObject var coordinator: OcrFlowCoordinator
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let session = coordinator.importSessionID
        Group {
            if let imported = coordinator.imported, let image = coordinator.displayImage {
                OcrRegionEditorView(coordinator: coordinator, imported: imported, image: image)
            } else if let batch = coordinator.batch, coordinator.showsBatchList {
                OcrBatchView(coordinator: coordinator, batch: batch)
                    .id(batch.id)
            } else {
                OcrImportView(coordinator: coordinator)
            }
        }
        .background {
            OcrPresentationWindowReader(onWindowChanged: coordinator.setPresentationWindow)
                .frame(width: 0, height: 0)
        }
        .sheet(item: $coordinator.importPicker, onDismiss: coordinator.importPickerDidDismiss) { picker in
            switch picker {
            case .photos:
                OcrPhotoPicker(
                    selectionLimit: coordinator.batchSelectionLimit,
                    onProviders: {
                        guard coordinator.selectionIsCurrent(session: session) else {
                            coordinator.importPicker = nil
                            return
                        }
                        coordinator.importProviders($0)
                    },
                    onCancel: {
                        if coordinator.importSessionID == session { coordinator.importPicker = nil }
                    }
                )
            case .camera:
                OcrCameraPicker(onImage: { image in
                    guard coordinator.selectionIsCurrent(session: session) else { return }
                    coordinator.importPicker = nil
                    coordinator.importUIKitImage(image, suggestedName: "camera.jpg")
                }, onCancel: {
                    if coordinator.importSessionID == session { coordinator.importPicker = nil }
                })
                .ignoresSafeArea()
            }
        }
        .fileImporter(isPresented: $coordinator.showsFileImporter, allowedContentTypes: [.image],
                      allowsMultipleSelection: true) { result in
            guard coordinator.selectionIsCurrent(session: session) else { return }
            coordinator.showsFileImporter = false
            switch result {
            case let .success(urls):
                coordinator.runBatchAction { try await coordinator.appendBatchFiles(urls) }
            case let .failure(error):
                coordinator.restoreBatchItemID = nil
                if (error as NSError).code != NSUserCancelledError { coordinator.notice = error.localizedDescription }
            }
        }
        .sheet(isPresented: Binding(get: { coordinator.resultState != nil }, set: { value in
            if !value { coordinator.resultState = nil }
        })) {
            OcrResultSheets(coordinator: coordinator)
                .disabled(coordinator.isBatchBusy || coordinator.isImporting || coordinator.isExporting)
                .interactiveDismissDisabled(true)
        }
        .modifier(OcrAuxiliaryPresentation(coordinator: coordinator, isActive: coordinator.resultState == nil))
        .onDrop(of: [UTType.image.identifier], isTargeted: nil) { providers in
            guard !coordinator.isBatchBusy, !coordinator.isImporting, coordinator.batchProgress == nil, coordinator.activeBatchItemID == nil,
                  coordinator.imported == nil, coordinator.batch?.status != .submitting else { return false }
            coordinator.importProviders(providers, forceBatch: true)
            return true
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { coordinator.backgroundBatch() }
        }
        .interactiveDismissDisabled(true)
    }
}

@MainActor
struct OcrRegionEditorView: View {
    @ObservedObject var coordinator: OcrFlowCoordinator
    let imported: OcrImportedImage
    let image: UIImage

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 20) {
                        Button("重置框位", action: coordinator.resetBoxes)
                        Button("查看原图") { coordinator.showsOriginal = true }
                        Button(coordinator.isExporting ? "正在导出…" : "导出相册", action: coordinator.exportOriginal)
                            .disabled(coordinator.isExporting)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .disabled(coordinator.isRecognizing)

                ZStack(alignment: .topTrailing) {
                    OcrRegionOverlayRepresentable(image: image, imported: imported, boxes: $coordinator.boxes,
                                                  selected: $coordinator.selectedRegion, zoom: $coordinator.zoom,
                                                  resetID: coordinator.resetID,
                                                  onWindowChanged: coordinator.setPresentationWindow)
                        .allowsHitTesting(!coordinator.isRecognizing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if coordinator.zoom > RegionViewport.zoomEpsilon {
                        Button(action: coordinator.restoreViewport) {
                            Text(String(format: "%.1f× · 还原", coordinator.zoom))
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .padding(12)
                        .disabled(coordinator.isRecognizing)
                    }
                    if coordinator.isRecognizing {
                        Color.black.opacity(0.35)
                        VStack(spacing: 16) {
                            ProgressView()
                            Text(coordinator.progress)
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                            Button("取消识别", action: coordinator.cancelRecognition)
                                .buttonStyle(.bordered)
                        }
                        .padding(24)
                        .frame(maxWidth: 320)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }

                VStack(spacing: 12) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(OcrRegionKind.allCases, id: \.self) { kind in
                                Button {
                                    coordinator.selectedRegion = kind
                                } label: {
                                    Text(kind.label)
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .foregroundStyle(Ink.color(kind.colorHex))
                                        .background(Ink.color(kind.colorHex).opacity(coordinator.selectedRegion == kind ? 0.25 : 0.08),
                                                    in: Capsule())
                                }
                                .accessibilityAddTraits(coordinator.selectedRegion == kind ? .isSelected : [])
                            }
                        }
                    }
                    Toggle("启用日文识别", isOn: $coordinator.japanese)
                        .font(.subheadline)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { recognitionButtons }
                        VStack(spacing: 8) { recognitionButtons }
                    }
                }
                .padding(16)
                .background(Ink.color(Ink.surface))
                .disabled(coordinator.isRecognizing)
            }
            .foregroundStyle(Ink.color(Ink.text))
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("框选识别")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: coordinator.leaveEditor) {
                        Label("返回", systemImage: "chevron.left")
                    }
                    .disabled(coordinator.isRecognizing)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        coordinator.showsDiagnostics = true
                    } label: {
                        Label("诊断日志", systemImage: "doc.text.magnifyingglass")
                    }
                    .disabled(coordinator.isRecognizing)
                }
            }
        }
    }

    private var recognitionButtons: some View {
        Group {
            Button("按框选区域识别", action: coordinator.recognizeRegions)
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
            Button("自动识别", action: coordinator.openOptions)
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
    }
}

@MainActor
private struct OcrPresentationWindowReader: UIViewRepresentable {
    var onWindowChanged: (UIWindow?) -> Void

    func makeUIView(context: Context) -> WindowView {
        let view = WindowView()
        view.onWindowChanged = onWindowChanged
        return view
    }

    func updateUIView(_ uiView: WindowView, context: Context) { uiView.onWindowChanged = onWindowChanged }

    final class WindowView: UIView {
        var onWindowChanged: (UIWindow?) -> Void = { _ in }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChanged(window)
        }
    }
}
