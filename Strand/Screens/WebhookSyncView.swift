#if os(macOS)
import SwiftUI
import StrandDesign
import WhoopStore

/// Settings screen for the Experimental daily webhook push (see `WebhookSync`). Default OFF. The user
/// enters the endpoint they own (e.g. an n8n Webhook node URL), an optional bearer token (Keychain) and
/// the evening time; NOOP then POSTs the day's data from all sources as one JSON object.
struct WebhookSyncView: View {
    @EnvironmentObject var repo: Repository
    @ObservedObject private var sync = WebhookSync.shared

    @State private var enabled = WebhookSync.shared.isEnabled
    @State private var endpoint = WebhookSync.shared.endpointText
    @State private var token = ""
    @State private var minutes = WebhookSync.shared.timeMinutes
    @State private var sendStatus: String?

    var body: some View {
        ScreenScaffold(
            title: "Daily webhook push",
            subtitle: "Experimental. Sends one JSON summary of the day (WHOOP, Garmin and any other source) to an endpoint you own, once each evening."
        ) {
            VStack(alignment: .leading, spacing: NoopMetrics.sectionGap) {
                endpointCard
                scheduleCard
            }
        }
    }

    private var endpointCard: some View {
        StrandCard(padding: 20) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Endpoint")
                    .font(StrandFont.headline).foregroundStyle(StrandPalette.textPrimary)
                TextField("https://n8n.example.com/webhook/…", text: $endpoint)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { saveEndpoint() }
                NoopButton("Save endpoint", systemImage: "checkmark", kind: .secondary) { saveEndpoint() }
                    .disabled(!endpointDirty || endpointInvalid)
                if endpointInvalid {
                    Text("Not accepted: use https://…, or http:// only for localhost / .local / a LAN IP, without user:password@.")
                        .font(StrandFont.caption).foregroundStyle(StrandPalette.statusWarning)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("The webhook URL NOOP should POST to. Nothing is sent while this is empty.")
                        .font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if sync.hasToken {
                    SecureField("Bearer token saved — type to replace", text: $token)
                        .textFieldStyle(.roundedBorder).onSubmit { saveToken() }
                } else {
                    SecureField("Bearer token (optional)", text: $token)
                        .textFieldStyle(.roundedBorder).onSubmit { saveToken() }
                }
                HStack {
                    NoopButton("Save token", systemImage: "key", kind: .secondary) { saveToken() }
                        .disabled(token.isEmpty)
                    if sync.hasToken {
                        NoopButton("Remove token", kind: .tertiary) { sync.setToken("") }
                    }
                }
                Text("The token is kept in the macOS Keychain and sent as an Authorization: Bearer header. Plain http is only accepted for local-network addresses.")
                    .font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var scheduleCard: some View {
        StrandCard(padding: 20, tint: enabled && !endpointInvalid ? StrandPalette.accent : nil) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Send every evening")
                            .font(StrandFont.body).foregroundStyle(StrandPalette.textPrimary)
                        Text("Needs NOOP to be running at that time. If the Mac was asleep or the app closed, it sends once when you next open it or wake the Mac.")
                            .font(StrandFont.footnote).foregroundStyle(StrandPalette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Toggle("Send every evening", isOn: $enabled)
                        .labelsHidden().toggleStyle(.switch).tint(StrandPalette.accent)
                        .disabled(sync.endpoint == nil || endpointDirty)
                        .onChangeCompat(of: enabled) { sync.setEnabled($0, repo: repo) }
                }
                DatePicker("Time", selection: timeBinding, displayedComponents: .hourAndMinute)
                    .font(StrandFont.body)
                statusLine
                NoopButton(sync.isRunning ? "Sending…" : "Send now",
                           systemImage: "paperplane", kind: .primary, fullWidth: true) {
                    Task { sendStatus = await sync.sendNow(repo: repo) }
                }
                .disabled(sync.endpoint == nil || endpointDirty || sync.isRunning)
                if let s = sendStatus {
                    Text(s).font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
                }
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        if let err = sync.lastError {
            Text("Last attempt failed: \(err)")
                .font(StrandFont.caption).foregroundStyle(StrandPalette.statusWarning)
                .fixedSize(horizontal: false, vertical: true)
        } else if sync.lastSuccessMs > 0 {
            let when = Date(timeIntervalSince1970: Double(sync.lastSuccessMs) / 1000)
                .formatted(date: .abbreviated, time: .shortened)
            Text("Last sent: \(when)")
                .font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
        } else {
            Text("Nothing sent yet.").font(StrandFont.caption).foregroundStyle(StrandPalette.textTertiary)
        }
    }

    /// The text field differs from the endpoint NOOP actually uses. Nothing is sent to a half-typed URL:
    /// edits stay local until saved, and the switch / Send now stay off while they are pending.
    private var endpointDirty: Bool {
        endpoint.trimmingCharacters(in: .whitespacesAndNewlines) != sync.endpointText
    }

    private func saveEndpoint() {
        guard !endpointInvalid else { return }
        sync.setEndpoint(endpoint, repo: repo)
        endpoint = sync.endpointText
    }

    private var endpointInvalid: Bool {
        !endpoint.trimmingCharacters(in: .whitespaces).isEmpty && WebhookPayload.validatedEndpoint(endpoint) == nil
    }

    /// Minutes-since-midnight ⇄ a Date today, so the system time picker can drive the setting.
    private var timeBinding: Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
        } set: { d in
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            minutes = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            sync.setTimeMinutes(minutes, repo: repo)
        }
    }

    private func saveToken() {
        sync.setToken(token)
        token = ""
    }
}
#endif
