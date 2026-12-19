import Foundation
import Observation

@Observable @MainActor
final class DiagnosticsStore {
    private let diagnosticExplanationService: DiagnosticExplanationService

    init(service: DiagnosticExplanationService) {
        diagnosticExplanationService = service
    }

    deinit {
        diagnosticExplanationTask?.cancel()
    }

    private(set) var networkDiagnosticReport = NetworkDiagnosticReport.placeholder
    private(set) var networkDiagnosticReportDate: Date?
    private(set) var diagnosticExplanation: DiagnosticExplanation?
    private(set) var diagnosticExplanationDate: Date?
    private(set) var isDiagnosticExplanationStale = false
    private(set) var diagnosticModelAvailability: DiagnosticModelAvailability = .unavailable
    private(set) var isExplainingDiagnosis = false
    private(set) var diagnosticExplanationDidFallback = false
    private var diagnosticExplanationContext: DiagnosticExplanationContext?
    private var lastDiagnosticSnapshot: NetworkDiagnosticSnapshot?
    private var diagnosticExplanationGeneration = 0
    @ObservationIgnored private var diagnosticExplanationTask: Task<Void, Never>?
    private(set) var networkDiagnosticRevision = 0
    var isRunningNetworkDiagnosis = false
    private(set) var networkPortChecks: [NetworkPortCheck] = []
    private(set) var networkDNSChecks: [NetworkDNSCheck] = []
    private(set) var networkEndpointChecks: [NetworkEndpointCheck] = []

    func changeLanguage(_ language: AppLanguage) {
        cancelDiagnosticExplanation()
        diagnosticExplanationDidFallback = false
        if let lastDiagnosticSnapshot {
            networkDiagnosticReport = NetworkDiagnosticEngine.report(
                snapshot: lastDiagnosticSnapshot,
                language: language
            )
        }
        if let diagnosticExplanationContext {
            diagnosticExplanation = diagnosticExplanationService.ruleExplanation(
                context: diagnosticExplanationContext, language: language
            )
        } else {
            diagnosticExplanation = nil
            diagnosticExplanationDate = nil
            isDiagnosticExplanationStale = false
        }
    }

    func publish(_ snapshot: NetworkDiagnosticSnapshot, hasSystemProxyError: Bool, language: AppLanguage) {
        lastDiagnosticSnapshot = snapshot
        networkPortChecks = snapshot.portChecks
        networkDNSChecks = snapshot.dnsChecks
        networkEndpointChecks = snapshot.endpointChecks
        networkDiagnosticReport = NetworkDiagnosticEngine.report(snapshot: snapshot, language: language)
        networkDiagnosticReportDate = Date()
        diagnosticExplanationDate = networkDiagnosticReportDate
        isDiagnosticExplanationStale = false
        let context = DiagnosticExplanationContext(
            snapshot: snapshot, hasSystemProxyError: hasSystemProxyError
        )
        diagnosticExplanationContext = context
        diagnosticExplanation = diagnosticExplanationService.ruleExplanation(context: context, language: language)
        diagnosticExplanationDidFallback = false
        refreshDiagnosticModelAvailability()
    }

    func refreshDiagnosticModelAvailability() {
        diagnosticModelAvailability = diagnosticExplanationService.availability()
    }

    func cancelDiagnosticExplanation() {
        diagnosticExplanationGeneration += 1
        diagnosticExplanationTask?.cancel()
        diagnosticExplanationTask = nil
        isExplainingDiagnosis = false
    }

    func explainNetworkDiagnosis(language: AppLanguage) async {
        guard !isExplainingDiagnosis, !isRunningNetworkDiagnosis,
              networkDiagnosticReportDate != nil, let context = diagnosticExplanationContext else { return }
        refreshDiagnosticModelAvailability()
        diagnosticExplanationGeneration += 1
        let request = diagnosticExplanationGeneration
        let revision = networkDiagnosticRevision
        let requestedLanguage = language
        let service = diagnosticExplanationService
        isExplainingDiagnosis = true
        diagnosticExplanationDidFallback = false
        let task = Task { [weak self] in
            defer {
                if let self, self.diagnosticExplanationGeneration == request {
                    self.isExplainingDiagnosis = false
                    self.diagnosticExplanationTask = nil
                }
            }
            do {
                let explanation = try await service.explain(context: context, language: requestedLanguage)
                try Task.checkCancellation()
                guard let self, self.diagnosticExplanationGeneration == request,
                      self.networkDiagnosticRevision == revision else { return }
                self.diagnosticExplanation = explanation
                self.diagnosticExplanationDidFallback = explanation.source == .rules
            } catch {
                guard !Task.isCancelled, let self, self.diagnosticExplanationGeneration == request,
                      self.networkDiagnosticRevision == revision else { return }
                self.diagnosticExplanation = service.ruleExplanation(context: context, language: requestedLanguage)
                self.diagnosticExplanationDidFallback = true
            }
        }
        diagnosticExplanationTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func invalidate() {
        cancelDiagnosticExplanation()
        diagnosticExplanationContext = nil
        lastDiagnosticSnapshot = nil
        isDiagnosticExplanationStale = diagnosticExplanation != nil
        diagnosticExplanationDidFallback = false
        networkDiagnosticRevision += 1
        networkDiagnosticReport = .placeholder
        networkDiagnosticReportDate = nil
        networkPortChecks = []
        networkDNSChecks = []
        networkEndpointChecks = []
    }

}
