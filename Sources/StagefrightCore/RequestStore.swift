import Foundation
import Synchronization

public enum RequestStoreChange: Equatable, Sendable {
    case submitted(UUID)
    case stateChanged(UUID)
    case recoveredExecutions
    case rulesChanged
    case scoresChanged
    case bindingsChanged
}

public final class RequestStore: Sendable {
    private let database: Mutex<SQLiteDatabase>
    private let authority: Mutex<(any ApprovalRuleAuthority)?>
    // A retry can re-arm a consumed Keychain grant only in the process that claimed it.
    private let reservedGrants = Mutex<[UUID: ApprovalRule]>([:])
    private let approvedSeeds = Mutex<[UUID: ApprovalRule]>([:])
    private let acceptingRules = Atomic(true)
    private let ruleAssessmentModel = Mutex<String?>(nil)
    private let clock: @Sendable () -> Date
    private let onChange: @Sendable (RequestStoreChange) -> Void

    public init(
        databaseURL: URL,
        ruleAuthority: (any ApprovalRuleAuthority)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        onChange: @escaping @Sendable (RequestStoreChange) -> Void = { _ in }
    ) throws {
        let database = try SQLiteDatabase.open(url: databaseURL, migrate: Self.migrate)
        try database.execute("""
            CREATE TEMP TABLE review_activity (slot INTEGER PRIMARY KEY, request_id TEXT NOT NULL);
            CREATE TEMP TRIGGER record_review_activity AFTER UPDATE OF state ON main.requests
            WHEN NEW.state != OLD.state AND NEW.state != 'pending'
            BEGIN
                INSERT OR REPLACE INTO review_activity VALUES (1, NEW.id);
            END;
            """)
        self.database = Mutex(database)
        self.authority = Mutex(ruleAuthority)
        self.clock = clock
        self.onChange = onChange
    }

    @discardableResult
    public func saveBinding(_ binding: BindingDefinition, description: String? = nil) throws -> BindingVersion {
        try validate(binding)
        if let description { try BindingSummary.validateDescription(description) }
        let definition = try JSONEncoder().encode(binding)
        let (version, changed) = try database.withLock { database in
            try database.transaction {
                if let current = try Self.activeBinding(binding.id, in: database), current.definition == binding {
                    let changed = try Self.updateDescription(description, id: binding.id, in: database)
                    return (current, changed)
                }

                let revision = try database.read(
                    "SELECT COALESCE(MAX(revision), 0) + 1 FROM binding_versions WHERE id = ?",
                    [.text(binding.id)]
                ) { $0.integer(0) }.first ?? 1
                try database.write(
                    "INSERT INTO binding_versions (id, revision, definition) VALUES (?, ?, ?)",
                    [.text(binding.id), .integer(Int64(revision)), .blob(definition)]
                )
                try database.write(
                    """
                    INSERT INTO active_bindings (id, revision) VALUES (?, ?)
                    ON CONFLICT(id) DO UPDATE SET revision = excluded.revision
                    """,
                    [.text(binding.id), .integer(Int64(revision))]
                )
                _ = try Self.updateDescription(description, id: binding.id, in: database)
                return (BindingVersion(definition: binding, revision: revision), true)
            }
        }
        if changed { onChange(.bindingsChanged) }
        return version
    }

    public func binding(_ id: String) throws -> BindingVersion? {
        try database.withLock { database in
            try Self.activeBinding(id, in: database)
        }
    }

    public func bindings() throws -> [BindingVersion] {
        try database.withLock { database in
            try database.read(Self.activeBindingsSQL + " ORDER BY active_bindings.id", [], Self.decodeBinding)
        }
    }

    public func configuredBindings() throws -> [ConfiguredBinding] {
        try database.withLock { database in
            try database.read(Self.activeBindingsSQL + " ORDER BY active_bindings.id", [], Self.decodeConfiguredBinding)
        }
    }

    public func bindingPage(after cursor: String?) throws -> BindingPage {
        if let cursor, !validBindingID(cursor) { throw RequestStoreError.invalidRequest("Invalid binding cursor.") }
        let pageSize = 16
        let rows = try database.withLock { database in
            try database.read(Self.activeBindingsSQL + " WHERE active_bindings.id > ? ORDER BY active_bindings.id LIMIT ?",
                              [.text(cursor ?? ""), .integer(Int64(pageSize + 1))], Self.decodeConfiguredBinding)
        }
        let summaries = rows.prefix(pageSize).map { binding in
            BindingSummary(binding: binding.id, command: binding.version.definition.primaryExecutable.name,
                           attachedCommands: binding.version.definition.attachedExecutables.map(\.name),
                           description: binding.description)
        }
        return BindingPage(bindings: summaries, nextCursor: rows.count > summaries.count ? summaries.last?.binding : nil)
    }

    public func setDescription(_ description: String, for version: BindingVersion) throws {
        try BindingSummary.validateDescription(description)
        let changed = try database.withLock { database in
            try database.transaction {
                guard try Self.activeBinding(version.id, in: database) == version else {
                    throw RequestStoreError.invalidBinding("The binding changed. Reopen it before editing its description.")
                }
                return try Self.updateDescription(description, id: version.id, in: database)
            }
        }
        if changed { onChange(.bindingsChanged) }
    }

    private static func updateDescription(_ description: String?, id: String, in database: SQLiteDatabase) throws -> Bool {
        guard let description else { return false }
        return try database.write("UPDATE active_bindings SET description = ? WHERE id = ? AND description != ?",
                                  [.text(description), .text(id), .text(description)]) == 1
    }

    private static func decodeConfiguredBinding(_ row: SQLiteRow) throws -> ConfiguredBinding {
        guard let description = row.text(2) else { throw RequestStoreError.corruptStorage }
        return ConfiguredBinding(version: try decodeBinding(row), description: description)
    }

    @discardableResult
    public func removeBinding(_ id: String) throws -> Bool {
        let removed = try database.withLock {
            try $0.write("DELETE FROM active_bindings WHERE id = ?", [.text(id)]) == 1
        }
        if removed { onChange(.bindingsChanged) }
        return removed
    }

    public func configureRuleAuthority(_ value: any ApprovalRuleAuthority) {
        authority.withLock { $0 = value }
    }

    public func setRuleAssessmentModel(_ model: String?) {
        ruleAssessmentModel.withLock { $0 = model?.isEmpty == false ? model : nil }
    }

    public func stopAutoApprovals() {
        database.withLock { _ in acceptingRules.store(false, ordering: .relaxed) }
    }

    public func approvalRules() throws -> [ApprovalRule] {
        try database.withLock { try $0.read("SELECT definition FROM approval_rules ORDER BY rowid", [], Self.decodeRule) }
    }

    public func pruneGrants() throws {
        let changed = try database.withLock { database in
            let grants = try database.read("SELECT definition FROM approval_rules WHERE grant_digest IS NOT NULL", [], Self.decodeRule)
            let now = clock()
            var removed = false
            for rule in grants {
                let active = try Self.activeBinding(rule.bindingID, in: database)
                guard active != rule.binding || rule.temporary?.isValid(at: now) == false else { continue }
                guard let authority = authority.withLock({ $0 }) else { continue }
                do { try authority.revoke(rule) }
                catch { continue }
                try database.write("DELETE FROM approval_rules WHERE id = ?", [.text(rule.id.uuidString)])
                removed = true
            }
            return removed
        }
        if changed { onChange(.rulesChanged) }
    }

    private static func decodeRule(_ row: SQLiteRow) throws -> ApprovalRule {
        guard let data = row.blob(0) else { throw RequestStoreError.corruptStorage }
        return try JSONDecoder().decode(ApprovalRule.self, from: data)
    }

    @discardableResult
    public func saveRule(for reviewed: RequestSnapshot, regex: String?, thisSession: Bool) throws -> ApprovalRule {
        let rule = try ApprovalRule(request: reviewed, regex: regex, thisSession: thisSession)
        let data = try JSONEncoder().encode(rule)
        return try database.withLock { database in
            try database.transaction {
                guard let current = try Self.request(reviewed.id, in: database),
                      current.state == .pending, current.request == reviewed else { throw RequestStoreError.reviewChanged }
                guard try Self.activeBinding(reviewed.binding.id, in: database) == reviewed.binding else {
                    throw RequestStoreError.bindingChanged
                }
                guard let authority = authority.withLock({ $0 }) else {
                    throw RequestStoreError.invalidRequest("Rule authorization storage is unavailable.")
                }
                let existing = try database.read(
                    Self.rulesForBinding,
                    [.text(rule.bindingID), .integer(Int64(rule.revision))],
                    Self.decodeRule
                )
                if let saved = try existing.first(where: { try $0.hasSamePolicy(as: rule) && authority.permits($0) }) { return saved }
                try database.write("INSERT INTO approval_rules(id, binding, revision, definition) VALUES (?, ?, ?, ?)",
                                   [.text(rule.id.uuidString), .text(rule.bindingID), .integer(Int64(rule.revision)), .blob(data)])
                try authority.grant(rule)
                return rule
            }
        }
    }

    public func revokeRule(_ rule: ApprovalRule) throws {
        let id = rule.id
        let returned = try database.withLock { database in
            try database.transaction {
                guard let authority = authority.withLock({ $0 }) else {
                    throw RequestStoreError.invalidRequest("Rule authorization storage is unavailable.")
                }
                try authority.revoke(rule)
                reservedGrants.withLock { $0 = $0.filter { $0.value.id != rule.id } }
                approvedSeeds.withLock { $0 = $0.filter { $0.value.id != rule.id } }
                try database.write("DELETE FROM approval_rules WHERE id = ?", [.text(id.uuidString)])
                return try database.read("""
                    UPDATE requests SET state = 'pending', approval_rule = NULL
                    WHERE state = 'approved' AND approval_rule = ? RETURNING id
                    """, [.text(id.uuidString)], Self.decodeID)
            }
        }
        onChange(.rulesChanged)
        for requestID in returned { onChange(.submitted(requestID)) }
        if !returned.isEmpty { onChange(.recoveredExecutions) }
    }

    public func existingSubmission(_ request: SubmitRequest) throws -> RequestResult? {
        try validate(request)
        let digest = RequestReceipt.digest(request.receipt)
        return try database.withLock { try Self.existingSubmission(request, digest: digest, in: $0) }
    }

    public func submit(
        _ request: SubmitRequest,
        workingDirectoryIdentity: WorkingDirectoryIdentity,
        effectiveDirectory: String? = nil,
        inspectedCommand: CommandInspection? = nil,
        onAutoApproval: (@Sendable (RequestSnapshot, ApprovalRule) -> Void)? = nil
    ) throws -> RequestResult {
        try validate(request)
        if let inspectedCommand, request.command?.utf8.elementsEqual(inspectedCommand.command.utf8) != true {
            throw RequestStoreError.invalidRequest("The inspected executable does not belong to this command.")
        }
        let digest = RequestReceipt.digest(request.receipt)
        let submittedAt = clock()
        let (result, inserted, automatic): (RequestResult, Bool, (RequestSnapshot, ApprovalRule)?) = try database.withLock { database in
            try database.transaction {
                if let existing = try Self.existingSubmission(request, digest: digest, in: database) {
                    return (existing, false, nil)
                }
                let binding = try Self.resolveBinding(request, inspected: inspectedCommand?.executable, in: database)
                let (executable, origin) = try Self.resolveCommand(
                    request.command, binding: binding.definition, inspected: inspectedCommand?.executable
                )
                let seedDigest = request.grantMode.flatMap { _ in request.grantHandle.map(RequestReceipt.digest) }
                if let seedDigest, try !database.read(
                    "SELECT 1 FROM requests WHERE grant_seed_digest = ?",
                    [.blob(seedDigest)],
                    { $0.integer(0) }
                ).isEmpty {
                    throw RequestStoreError.invalidRequest("That grant key already belongs to another request.")
                }
                let id = UUID()
                let stored = StoredSubmission(
                    request, identity: workingDirectoryIdentity, effectiveDirectory: effectiveDirectory,
                    executable: executable, origin: origin
                )
                let submission = try JSONEncoder().encode(stored)
                try database.write(
                    """
                    INSERT INTO requests (id, receipt_digest, binding, binding_revision, submission, submitted_at, grant_seed_digest)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    [.text(id.uuidString), .blob(digest), .text(binding.id), .integer(Int64(binding.revision)),
                     .blob(submission), .real(submittedAt.timeIntervalSince1970), seedDigest.map(SQLiteValue.blob) ?? .null]
                )
                if request.codexEnvironment != nil {
                    try database.write("INSERT INTO codex_notices (request_id) VALUES (?)", [.text(id.uuidString)])
                }
                if request.interactive != true, request.grantMode == nil, onAutoApproval != nil,
                   acceptingRules.load(ordering: .relaxed), let authority = authority.withLock({ $0 }) {
                    let snapshot = stored.snapshot(
                        id: id,
                        binding: binding,
                        submittedAt: Date(timeIntervalSince1970: submittedAt.timeIntervalSince1970)
                    )
                    if let matched = try Self.matchRule(snapshot, at: clock(), authority: authority, database: database) {
                        let model = ruleAssessmentModel.withLock { $0 }
                        try database.write("""
                            UPDATE requests SET state = 'approved', approval_rule = ?,
                                automatic_score_model = ?, automatic_score_revision = ? WHERE id = ?
                            """, [.text(matched.id.uuidString), model.map(SQLiteValue.text) ?? .null,
                              .integer(model == nil ? 0 : 1), .text(id.uuidString)])
                        return (RequestResult(id: id, state: .approved, completion: nil), true, (snapshot, matched))
                    }
                }
                if request.grantMode == nil, request.grantHandle != nil {
                    throw RequestStoreError
                        .invalidRequest("No active grant covers this attempt. Submit without the handle for fresh review.")
                }
                return (RequestResult(id: id, state: .pending, completion: nil), true, nil)
            }
        }
        if let automatic {
            onChange(.stateChanged(result.id))
            onAutoApproval?(automatic.0, automatic.1)
        } else if inserted { onChange(.submitted(result.id)) }
        return result
    }

    private static let rulesForBinding = "SELECT definition FROM approval_rules WHERE binding = ? AND revision = ? AND grant_digest IS NULL ORDER BY rowid"

    private static func matchRule(_ snapshot: RequestSnapshot, at now: Date, authority: any ApprovalRuleAuthority,
                                  database: SQLiteDatabase) throws -> ApprovalRule? {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(100))
        var encodedCommand: String?
        let query: String
        let parameters: [SQLiteValue]
        if let digest = snapshot.grantHandleDigest {
            query = "SELECT definition FROM approval_rules WHERE grant_digest = ?"
            parameters = [.blob(digest)]
        } else {
            query = rulesForBinding
            parameters = [.text(snapshot.binding.id), .integer(Int64(snapshot.binding.revision))]
        }
        return try database.firstMatch(query, parameters,
                                       while: { ContinuousClock.now < deadline }) { row in
            let rule = try decodeRule(row)
            guard rule.temporary?.handleDigest == snapshot.grantHandleDigest,
                  rule.temporary?.isValid(at: now) != false else { return nil }
            if case .regex = rule.match, encodedCommand == nil { encodedCommand = ApprovalRule.command(snapshot) }
            guard rule.matches(snapshot, command: encodedCommand ?? "") else { return nil }
            if rule.temporary != nil {
                let busy = try database.read("SELECT 1 FROM requests WHERE approval_rule = ? AND state IN ('approved','running') LIMIT 1",
                                             [.text(rule.id.uuidString)]) { $0.integer(0) }
                guard busy.isEmpty else { throw RequestStoreError.invalidRequest("An attempt is already in progress for this grant.") }
                do { return try authority.permits(rule) ? rule : nil }
                catch {
                    throw RequestStoreError
                        .invalidRequest("Stagefright could not access the grant in Keychain. Retry when Keychain is available.")
                }
            }
            return (try? authority.permits(rule)) == true ? rule : nil
        }
    }

    public func result(receipt: String) throws -> RequestResult {
        guard RequestReceipt.isValid(receipt) else { throw RequestStoreError.requestNotFound }
        let digest = RequestReceipt.digest(receipt)
        return try database.withLock { database in
            let results = try database.read(
                "SELECT id, state, completion, \(Self.grantDecisionSQL) FROM requests WHERE receipt_digest = ?", [.blob(digest)]
            ) { try Self.decodeResult($0, decisionColumn: 3) }
            guard let result = results.first else { throw RequestStoreError.requestNotFound }
            return result
        }
    }

    public func request(_ id: UUID) throws -> RequestRecord? {
        try database.withLock { try Self.request(id, in: $0) }
    }

    public func queue() throws -> [RequestRecord] {
        try database.withLock {
            try $0.read(Self.recordSQL + " WHERE state = 'pending' ORDER BY position", [], Self.decodeRecord)
        }
    }

    public func latestReviewActivity() throws -> RequestRecord? {
        try database.withLock {
            try $0.read(Self.recordSQL + " JOIN temp.review_activity ON request_id = requests.id WHERE state != 'pending'",
                        [], Self.decodeRecord).first
        }
    }

    public func requests() throws -> [RequestRecord] {
        try database.withLock { try $0.read(Self.recordSQL + " ORDER BY position", [], Self.decodeRecord) }
    }

    public func grantAndApprove(_ reviewed: RequestSnapshot) throws -> ApprovalRule {
        let rule = try database.withLock { database in
            let rule = try database.transaction {
                guard let current = try Self.request(reviewed.id, in: database), current.state == .pending,
                      current.request == reviewed else { throw RequestStoreError.reviewChanged }
                guard try Self.activeBinding(reviewed.binding.id, in: database) == reviewed.binding else {
                    throw RequestStoreError.bindingChanged
                }
                guard authority.withLock({ $0 != nil }) else {
                    throw RequestStoreError.invalidRequest("Grant authorization storage is unavailable.")
                }
                let rule = try ApprovalRule(granting: reviewed, at: clock())
                guard let grant = rule.temporary else { throw RequestStoreError.corruptStorage }
                try database.write("INSERT INTO approval_rules(id, binding, revision, definition, grant_digest) VALUES (?, ?, ?, ?, ?)",
                                   [.text(rule.id.uuidString), .text(rule.bindingID), .integer(Int64(rule.revision)),
                                    .blob(try JSONEncoder().encode(rule)), .blob(grant.handleDigest)])
                try database.write("UPDATE requests SET state = 'approved', approval_rule = ? WHERE id = ?",
                                   [.text(rule.id.uuidString), .text(reviewed.id.uuidString)])
                return rule
            }
            approvedSeeds.withLock { $0[reviewed.id] = rule }
            return rule
        }
        onChange(.rulesChanged)
        onChange(.stateChanged(reviewed.id))
        return rule
    }

    package func checkGrantExpiry(_ rule: ApprovalRule) throws {
        if rule.temporary?.isValid(at: clock()) == false {
            throw RequestStoreError.invalidRequest("The temporary grant expired before launch.")
        }
    }

    @discardableResult
    public func approve(_ reviewed: RequestSnapshot) throws -> Bool {
        let id = reviewed.id
        let approved = try database.withLock { database in
            try database.transaction {
                guard let current = try Self.request(id, in: database), current.state == .pending else {
                    return false
                }
                guard current.request == reviewed else { throw RequestStoreError.reviewChanged }
                guard try Self.activeBinding(reviewed.binding.id, in: database) == reviewed.binding else {
                    throw RequestStoreError.bindingChanged
                }
                return try database.write(
                    "UPDATE requests SET state = 'approved' WHERE id = ?",
                    [.text(id.uuidString)]
                ) == 1
            }
        }
        if approved { onChange(.stateChanged(id)) }
        return approved
    }

    @discardableResult
    public func deny(_ id: UUID, reason: String? = nil) throws -> Bool {
        if let reason, reason.utf8.count > StagefrightLimits.reasonBytes || reason.utf8.contains(0) {
            throw RequestStoreError.invalidRequest("The denial reason exceeds the size limit or contains a NUL.")
        }
        let remark = reason.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let completion = try JSONEncoder().encode(RequestCompletion.denied(reason: remark))
        let denied = try database.withLock {
            try $0.write(
                "UPDATE requests SET state = 'denied', completion = ? WHERE id = ? AND state = 'pending'",
                [.blob(completion), .text(id.uuidString)]
            ) == 1
        }
        if denied { onChange(.stateChanged(id)) }
        return denied
    }

    public func claim(_ reviewed: RequestSnapshot, ruleID: UUID? = nil) throws -> ExecutionClaim? {
        let (claim, failure): (ExecutionClaim?, RequestStoreError?) = try database.withLock { database in
            try database.transaction {
                let id = SQLiteValue.text(reviewed.id.uuidString)
                guard let current = try Self.request(reviewed.id, in: database), current.state == .approved,
                      current.approvalRuleID == ruleID else {
                    return (nil, nil)
                }
                guard current.request == reviewed, !reviewed.interactive || ruleID == nil else {
                    if let seed = approvedSeeds.withLock({ $0.removeValue(forKey: reviewed.id) }) {
                        try database.write("DELETE FROM approval_rules WHERE id = ?", [.text(seed.id.uuidString)])
                    }
                    try database.write("UPDATE requests SET state = 'pending', approval_rule = NULL WHERE id = ?", [id])
                    return (nil, .reviewChanged)
                }
                let claimID = UUID()
                if let ruleID {
                    let stored = try database.read(
                        "SELECT definition FROM approval_rules WHERE id = ?",
                        [.text(ruleID.uuidString)],
                        Self.decodeRule
                    ).first
                    let seed = approvedSeeds.withLock { $0.removeValue(forKey: reviewed.id) }
                    do {
                        guard let rule = stored, rule.id == ruleID else { throw RequestStoreError.reviewChanged }
                        guard rule.temporary?.isValid(at: clock()) != false else { throw RequestStoreError.reviewChanged }
                        if let grant = rule.temporary {
                            guard let authority = authority.withLock({ $0 }) else { throw RequestStoreError.reviewChanged }
                            if reviewed.grantMode != nil {
                                guard let seed, try seed.fingerprint() == rule.fingerprint() else { throw RequestStoreError.reviewChanged }
                                if grant.expiresAt != nil { try authority.grant(seed) }
                            } else if grant.expiresAt == nil {
                                guard try authority.permits(rule) else { throw RequestStoreError.reviewChanged }
                                try authority.revoke(rule)
                            }
                            if grant.expiresAt == nil { reservedGrants.withLock { $0[claimID] = rule } }
                        }
                    } catch {
                        if reviewed.grantMode != nil || stored?.temporary?.isValid(at: clock()) == false {
                            try database.write("DELETE FROM approval_rules WHERE id = ?", [.text(ruleID.uuidString)])
                            if let stored, stored.temporary?.expiresAt != nil { try? authority.withLock { try $0?.revoke(stored) } }
                        }
                        try database.write("UPDATE requests SET state = 'pending', approval_rule = NULL WHERE id = ?", [id])
                        let failure: RequestStoreError = (error as? RequestStoreError) == .reviewChanged ? .reviewChanged :
                            .invalidRequest("Stagefright could not authorize this grant in Keychain. The request is back in review.")
                        return (nil, failure)
                    }
                }
                try database.write(
                    "UPDATE requests SET state = 'running', claim_id = ? WHERE id = ?",
                    [.text(claimID.uuidString), id]
                )
                return (ExecutionClaim(request: reviewed, claimID: claimID), nil)
            }
        }
        if claim != nil || failure != nil { onChange(.stateChanged(reviewed.id)) }
        if let failure {
            onChange(.rulesChanged)
            throw failure
        }
        return claim
    }

    package func permitsLaunch(_ rule: ApprovalRule, claim: ExecutionClaim) throws -> Bool {
        try database.withLock { _ in
            try checkGrantExpiry(rule)
            if let grant = rule.temporary, grant.expiresAt == nil {
                guard let reserved = reservedGrants.withLock({ $0[claim.claimID] }) else { return false }
                return try reserved.fingerprint() == rule.fingerprint()
            }
            return try authority.withLock { try $0?.permits(rule) == true }
        }
    }

    @discardableResult
    public func finish(_ claim: ExecutionClaim, with result: ExecutionResult) throws -> Bool {
        let state: RequestState = result.succeeded ? .succeeded : .failed
        let stored = claim.request.interactive ? ExecutionResult(termination: result.termination, outputCaptured: false) : result.bounded
        return try finish(claim, state: state, with: .execution(stored))
    }

    @discardableResult
    public func finishUnknown(_ claim: ExecutionClaim) throws -> Bool {
        try finish(claim, state: .outcomeUnknown, with: .outcomeUnknown)
    }

    private func finish(_ claim: ExecutionClaim, state: RequestState, with outcome: RequestCompletion) throws -> Bool {
        let completion = try JSONEncoder().encode(outcome)
        let (finished, closed) = try database.withLock { database in
            let reserved = reservedGrants.withLock { $0[claim.claimID] }
            let updated = try database.transaction {
                let updated = try database.write("""
                    UPDATE requests SET state = ?, completion = ?, claim_id = NULL
                    WHERE id = ? AND state = 'running' AND claim_id = ?
                    """, [.text(state.rawValue), .blob(completion), .text(claim.request.id.uuidString), .text(claim.claimID.uuidString)]) == 1
                if updated, let reserved {
                    try database.write("DELETE FROM approval_rules WHERE id = ?", [.text(reserved.id.uuidString)])
                }
                return updated
            }
            guard updated, let reserved else { return (updated, false) }
            _ = reservedGrants.withLock { $0.removeValue(forKey: claim.claimID) }
            guard case .execution(let result) = outcome, case .exited(let status) = result.termination, status != 0,
                  let authority = authority.withLock({ $0 }), let grant = reserved.temporary,
                  (try? Self.activeBinding(reserved.bindingID, in: database)) == reserved.binding else { return (true, true) }
            do {
                try database.transaction {
                    try database.write("INSERT INTO approval_rules(id, binding, revision, definition, grant_digest) VALUES (?, ?, ?, ?, ?)",
                                       [.text(reserved.id.uuidString), .text(reserved.bindingID), .integer(Int64(reserved.revision)),
                                        .blob(try JSONEncoder().encode(reserved)), .blob(grant.handleDigest)])
                    try authority.grant(reserved)
                }
                return (true, false)
            } catch {
                try? authority.revoke(reserved)
                return (true, true)
            }
        }
        if closed { onChange(.rulesChanged) }
        if finished { onChange(.stateChanged(claim.request.id)) }
        return finished
    }

    @discardableResult
    public func recoverInterruptedExecutions() throws -> Int {
        let completion = try JSONEncoder().encode(RequestCompletion.outcomeUnknown)
        let recovered = try database.withLock { database in
            try database.transaction {
                try database.write("""
                    DELETE FROM approval_rules WHERE grant_digest IS NOT NULL AND id IN
                    (SELECT approval_rule FROM requests WHERE state = 'approved' AND grant_seed_digest IS NOT NULL)
                    """)
                let interruptedRules = try database.read("""
                    SELECT definition FROM approval_rules WHERE grant_digest IS NOT NULL AND id IN
                    (SELECT approval_rule FROM requests WHERE state = 'running')
                    """, [], Self.decodeRule)
                for rule in interruptedRules where rule.temporary?.expiresAt == nil {
                    try database.write("DELETE FROM approval_rules WHERE id = ?", [.text(rule.id.uuidString)])
                }
                let unknown = try database.write(
                    """
                    UPDATE requests SET state = 'outcomeUnknown', completion = ?, claim_id = NULL
                    WHERE state = 'running'
                    """,
                    [.blob(completion)]
                )
                let pending = try database.write("UPDATE requests SET state = 'pending', approval_rule = NULL WHERE state = 'approved'")
                return unknown + pending
            }
        }
        if recovered > 0 {
            onChange(.rulesChanged)
            onChange(.recoveredExecutions)
        }
        return recovered
    }

    public func claimNextCodexNotice() throws -> CodexNotice? {
        try database.withLock { database in
            try database.transaction {
                let notices = try database.read(
                    """
                    SELECT requests.id, requests.state, requests.submission
                    FROM codex_notices JOIN requests ON requests.id = codex_notices.request_id
                    WHERE codex_notices.delivery = 'pending' AND requests.completion IS NOT NULL
                    ORDER BY requests.position LIMIT 1
                    """, []
                ) { row in
                    guard let state = row.text(1).flatMap(RequestState.init(rawValue:)), state.isTerminal,
                          let data = row.blob(2) else { throw RequestStoreError.corruptStorage }
                    let submission = try JSONDecoder().decode(StoredSubmission.self, from: data)
                    guard let threadID = submission.codexThreadID, let environment = submission.codexEnvironment else {
                        throw RequestStoreError.corruptStorage
                    }
                    return CodexNotice(
                        requestID: try Self.decodeID(row), threadID: threadID, state: state, environment: environment
                    )
                }
                guard let notice = notices.first else { return nil }
                try database.write(
                    "UPDATE codex_notices SET delivery = 'claimed' WHERE request_id = ?",
                    [.text(notice.requestID.uuidString)]
                )
                return notice
            }
        }
    }

    @discardableResult
    public func finishCodexNotice(_ notice: CodexNotice, attempt: CodexNoticeAttempt) throws -> Bool {
        try database.withLock {
            try $0.write(
                "UPDATE codex_notices SET delivery = ? WHERE request_id = ? AND delivery = 'claimed'",
                [.text(attempt.rawValue), .text(notice.requestID.uuidString)]
            ) == 1
        }
    }

    @discardableResult
    public func recoverInterruptedCodexNotices() throws -> Int {
        try database.withLock {
            try $0.write("UPDATE codex_notices SET delivery = 'interrupted' WHERE delivery = 'claimed'")
        }
    }

    public func codexNoticeDelivery(for id: UUID) throws -> CodexNoticeDelivery? {
        try database.withLock {
            try $0.read("SELECT delivery FROM codex_notices WHERE request_id = ?", [.text(id.uuidString)]) { row in
                guard let delivery = row.text(0).flatMap(CodexNoticeDelivery.init(rawValue:)) else {
                    throw RequestStoreError.corruptStorage
                }
                return delivery
            }.first
        }
    }

    public func unfinishedRuleAssessments() throws -> [RequestRecord] {
        try database.withLock {
            try $0.read(
                Self.recordSQL + " WHERE approval_rule IS NOT NULL AND automatic_score_revision > 0 AND automatic_score_completion IS NULL",
                [],
                Self.decodeRecord
            )
        }
    }

    public func beginRuleAssessment(_ id: UUID, model: String?) throws -> ScoreAttempt? {
        let revision = try database.withLock {
            try $0.read("""
                UPDATE requests SET automatic_score_revision = automatic_score_revision + 1,
                    automatic_score_completion = NULL, automatic_score_model = ?
                WHERE id = ? AND approval_rule IS NOT NULL RETURNING automatic_score_revision
                """, [model.map(SQLiteValue.text) ?? .null, .text(id.uuidString)]) { $0.integer(0) }.first
        }
        guard let revision else { return nil }
        onChange(.scoresChanged)
        return ScoreAttempt(requestID: id, revision: revision)
    }

    public func beginScore(_ id: UUID, kind: ScoreKind = .secondOpinion, model: String? = nil) throws -> Int? {
        try beginScores([id], kind: kind, model: model).first?.revision
    }

    public func beginScores(
        _ ids: [UUID], kind: ScoreKind = .secondOpinion, model: String? = nil
    ) throws -> [ScoreAttempt] {
        guard !ids.isEmpty else { return [] }
        let selected = Set(ids)
        let score = kind.columnPrefix
        let resetDenialSuggestion = kind == .secondOpinion ? ", score_denial_suggestion = NULL" : ""
        let attempts = try database.withLock { database in
            try database.transaction {
                let pending = try database.read(
                    "SELECT id FROM requests WHERE state = 'pending' ORDER BY position", [], Self.decodeID
                )
                return try pending.filter { selected.contains($0) }.map { id in
                    guard let revision = try database.read(
                        """
                        UPDATE requests
                        SET position = (SELECT MAX(position) + 1 FROM requests),
                            \(score)_revision = \(score)_revision + 1,
                            \(score)_completion = NULL, \(score)_model = ?\(resetDenialSuggestion)
                        WHERE id = ? AND state = 'pending' RETURNING \(score)_revision
                        """,
                        [model.map(SQLiteValue.text) ?? .null, .text(id.uuidString)],
                        { $0.integer(0) }
                    ).first else { throw RequestStoreError.corruptStorage }
                    return ScoreAttempt(requestID: id, revision: revision)
                }
            }
        }
        if !attempts.isEmpty { onChange(.scoresChanged) }
        return attempts
    }

    @discardableResult
    public func finishScore(
        _ id: UUID, revision: Int, kind: ScoreKind = .secondOpinion, with outcome: ScoreCompletion
    ) throws -> Bool {
        guard revision > 0 else { return false }
        let bounded = outcome.bounded
        let completion = try JSONEncoder().encode(bounded)
        let score = kind.columnPrefix
        let denialUpdate: String
        let denialValue: [SQLiteValue]
        if kind == .secondOpinion, case .scored(let assessment) = bounded {
            denialUpdate = ", score_denial_suggestion = ?"
            denialValue = [assessment.recommendation == .deny
                ? (assessment.denialReason.map(SQLiteValue.text) ?? .null) : .null]
        } else {
            denialUpdate = ""
            denialValue = []
        }
        let eligible = kind == .automatic ? "(state = 'pending' OR approval_rule IS NOT NULL)" : "state = 'pending'"
        let finished = try database.withLock {
            try $0.write(
                """
                UPDATE requests SET \(score)_completion = ?\(denialUpdate)
                WHERE id = ? AND \(eligible) AND \(score)_revision = ? AND \(score)_completion IS NULL
                """,
                [.blob(completion)] + denialValue + [.text(id.uuidString), .integer(Int64(revision))]
            ) == 1
        }
        if finished { onChange(.scoresChanged) }
        return finished
    }

    private static let activeBindingsSQL = """
        SELECT active_bindings.revision, definition, description FROM active_bindings
        JOIN binding_versions USING (id, revision)
        """

    private static func activeBinding(_ id: String, in database: SQLiteDatabase) throws -> BindingVersion? {
        try database.read(activeBindingsSQL + " WHERE active_bindings.id = ?", [.text(id)], decodeBinding).first
    }

    private static func resolveBinding(
        _ request: SubmitRequest, inspected: PinnedExecutable?, in database: SQLiteDatabase
    ) throws -> BindingVersion {
        if let id = request.binding {
            guard let binding = try activeBinding(id, in: database) else { throw RequestStoreError.unknownBinding }
            return binding
        }
        guard let command = request.command else { throw RequestStoreError.unknownBinding }
        let candidates = try database.read(activeBindingsSQL + " ORDER BY active_bindings.id", [], decodeBinding).filter {
            $0.definition.pinnedExecutable(covering: command, resolvedPath: inspected?.path) != nil
        }
        guard candidates.count < 2 else { throw RequestStoreError.ambiguousBinding(candidates.map(\.id)) }
        guard let binding = candidates.first else { throw RequestStoreError.noBindingForCommand }
        return binding
    }

    private static func resolveCommand(
        _ command: String?, binding: BindingDefinition, inspected: PinnedExecutable?
    ) throws -> (PinnedExecutable, CommandOrigin) {
        guard let command else { return (binding.primaryExecutable, .primary) }
        if let pinned = binding.pinnedExecutable(covering: command, resolvedPath: inspected?.path) {
            return (pinned, pinned == binding.primaryExecutable ? .primary : .attached)
        }
        guard command.hasPrefix("/") else {
            throw RequestStoreError.invalidRequest(
                "The binding does not cover this command. Give the absolute path of an executable to run it with this binding."
            )
        }
        guard let inspected else { throw RequestStoreError.commandNotExecutable }
        return (inspected, .agentChosen)
    }

    private static let grantDecisionSQL = "CASE WHEN grant_seed_digest IS NOT NULL AND state != 'pending' THEN approval_rule IS NOT NULL END"

    private static let recordSQL = """
        SELECT requests.id, state, completion, binding_revision, definition, submission,
               submitted_at, score_revision, score_completion, score_model, score_denial_suggestion,
               automatic_score_revision, automatic_score_completion, automatic_score_model, approval_rule
        FROM requests JOIN binding_versions ON binding_versions.id = requests.binding
            AND binding_versions.revision = requests.binding_revision
        """

    private static func request(_ id: UUID, in database: SQLiteDatabase) throws -> RequestRecord? {
        try database.read(recordSQL + " WHERE requests.id = ?", [.text(id.uuidString)], decodeRecord).first
    }

    private static func existingSubmission(
        _ request: SubmitRequest,
        digest: Data,
        in database: SQLiteDatabase
    ) throws -> RequestResult? {
        try database.read(
            "SELECT id, state, completion, binding, submission, \(grantDecisionSQL) FROM requests WHERE receipt_digest = ?",
            [.blob(digest)]
        ) { row in
            guard let binding = row.text(3), let stored = row.blob(4) else {
                throw RequestStoreError.corruptStorage
            }
            let submission = try JSONDecoder().decode(StoredSubmission.self, from: stored)
            let sameBinding = request.binding.map { binding.utf8.elementsEqual($0.utf8) && !submission.isAutomaticMatch }
                ?? submission.isAutomaticMatch
            guard sameBinding, submission.matches(request) else {
                throw RequestStoreError.receiptConflict
            }
            return try decodeResult(row, decisionColumn: 5)
        }.first
    }

    private static func decodeID(_ row: SQLiteRow) throws -> UUID {
        guard let id = row.text(0).flatMap(UUID.init(uuidString:)) else {
            throw RequestStoreError.corruptStorage
        }
        return id
    }

    private static func decodeResult(_ row: SQLiteRow, decisionColumn: Int32? = nil) throws -> RequestResult {
        guard let state = row.text(1).flatMap(RequestState.init(rawValue:)) else {
            throw RequestStoreError.corruptStorage
        }
        let completion = try row.blob(2).map { try JSONDecoder().decode(RequestCompletion.self, from: $0) }
        let accepted = decisionColumn.flatMap { row.text($0) }.map { $0 == "1" }
        return RequestResult(grantAccepted: accepted, id: try decodeID(row), state: state, completion: completion)
    }

    private static func decodeBinding(_ row: SQLiteRow) throws -> BindingVersion {
        guard let definition = row.blob(1) else { throw RequestStoreError.corruptStorage }
        return try decodeBinding((row.integer(0), definition))
    }

    private static func decodeBinding(_ row: (Int, Data)) throws -> BindingVersion {
        do {
            let definition = try JSONDecoder().decode(BindingDefinition.self, from: row.1)
            try validate(definition)
            return BindingVersion(definition: definition, revision: row.0)
        } catch {
            throw RequestStoreError.corruptStorage
        }
    }

    private static func decodeRecord(_ row: SQLiteRow) throws -> RequestRecord {
        let result = try decodeResult(row)
        guard let definition = row.blob(4), let submission = row.blob(5) else {
            throw RequestStoreError.corruptStorage
        }
        let binding = try decodeBinding((row.integer(3), definition))
        let stored = try JSONDecoder().decode(StoredSubmission.self, from: submission)
        let score = try row.blob(8).map { try JSONDecoder().decode(ScoreCompletion.self, from: $0) }
        let automatic = try row.blob(12).map { try JSONDecoder().decode(ScoreCompletion.self, from: $0) }
        let denialSuggestion: String? = if case .scored(let assessment) = score, assessment.recommendation == .deny {
            row.text(10) ?? assessment.denialReason
        } else {
            nil
        }
        let snapshot = stored.snapshot(id: result.id, binding: binding, submittedAt: Date(timeIntervalSince1970: row.real(6)))
        return RequestRecord(
            request: snapshot,
            state: result.state,
            completion: result.completion,
            score: ScoreState(revision: row.integer(7), completion: score, model: row.text(9),
                              denialSuggestion: denialSuggestion),
            automaticScore: ScoreState(revision: row.integer(11), completion: automatic, model: row.text(13),
                                       denialSuggestion: nil),
            approvalRuleID: row.text(14).flatMap(UUID.init(uuidString:))
        )
    }

    private static func migrate(_ database: SQLiteDatabase) throws {
        try database.transaction {
            let version = try database.read("PRAGMA user_version") { $0.integer(0) }.first
            switch version {
            case 0:
                try database.execute("""
                    CREATE TABLE binding_versions (
                        id TEXT NOT NULL,
                        revision INTEGER NOT NULL CHECK (revision > 0),
                        definition BLOB NOT NULL,
                        PRIMARY KEY (id, revision)
                    ) STRICT;
                    CREATE TABLE active_bindings (
                        id TEXT PRIMARY KEY NOT NULL,
                        revision INTEGER NOT NULL,
                        FOREIGN KEY (id, revision) REFERENCES binding_versions (id, revision)
                    ) STRICT;
                    CREATE TABLE requests (
                        position INTEGER PRIMARY KEY,
                        id TEXT NOT NULL UNIQUE,
                        receipt_digest BLOB NOT NULL UNIQUE CHECK (length(receipt_digest) = 32),
                        binding TEXT NOT NULL,
                        binding_revision INTEGER NOT NULL,
                        submission BLOB NOT NULL,
                        submitted_at REAL NOT NULL,
                        state TEXT NOT NULL DEFAULT 'pending',
                        completion BLOB,
                        claim_id TEXT,
                        score_revision INTEGER NOT NULL DEFAULT 0 CHECK (score_revision >= 0),
                        score_completion BLOB,
                        FOREIGN KEY (binding, binding_revision) REFERENCES binding_versions (id, revision),
                        CHECK (state IN ('pending', 'approved', 'running', 'succeeded', 'failed', 'denied', 'outcomeUnknown')),
                        CHECK ((state IN ('succeeded', 'failed', 'denied', 'outcomeUnknown')) = (completion IS NOT NULL)),
                        CHECK ((state = 'running') = (claim_id IS NOT NULL)),
                        CHECK (score_completion IS NULL OR score_revision > 0)
                    ) STRICT;
                    CREATE INDEX requests_queue ON requests(state, position);
                    PRAGMA user_version=1;
                    """)
                try addScoringColumns(database)
                try createCodexNotices(database)
            case 1:
                try addScoringColumns(database)
                try createCodexNotices(database)
            case 2:
                try createCodexNotices(database)
            case 3, 4, 5, 6, 7, 8:
                break
            case .some(let version):
                throw RequestStoreError.unsupportedSchema(version)
            case nil:
                throw RequestStoreError.corruptStorage
            }
            if let version, version < 4 {
                try database.execute("ALTER TABLE active_bindings ADD COLUMN description TEXT NOT NULL DEFAULT '';")
            }
            if let version, version < 6 {
                try database.execute("""
                    CREATE TABLE approval_rules (
                        id TEXT PRIMARY KEY NOT NULL, binding TEXT NOT NULL, revision INTEGER NOT NULL,
                        definition BLOB NOT NULL,
                        FOREIGN KEY (binding, revision) REFERENCES binding_versions(id, revision)
                    ) STRICT;
                    CREATE INDEX approval_rules_binding ON approval_rules(binding, revision);
                    ALTER TABLE requests ADD COLUMN approval_rule TEXT;
                    PRAGMA user_version=6;
                    """)
            }
            if let version, version < 7 {
                try addGrantColumns(database)
            }
            if let version, version < 8 {
                // Older apps cannot safely interpret interactive approvals.
                try database.execute("PRAGMA user_version=8;")
            }
        }
    }

    private static func addScoringColumns(_ database: SQLiteDatabase) throws {
        try database.execute("""
            ALTER TABLE requests ADD COLUMN score_model TEXT;
            ALTER TABLE requests ADD COLUMN score_denial_suggestion TEXT;
            ALTER TABLE requests ADD COLUMN automatic_score_revision INTEGER NOT NULL DEFAULT 0
                CHECK (automatic_score_revision >= 0);
            ALTER TABLE requests ADD COLUMN automatic_score_completion BLOB
                CHECK (automatic_score_completion IS NULL OR automatic_score_revision > 0);
            ALTER TABLE requests ADD COLUMN automatic_score_model TEXT;
            PRAGMA user_version=2;
            """)
    }

    private static func createCodexNotices(_ database: SQLiteDatabase) throws {
        try database.execute("""
            CREATE TABLE codex_notices (
                request_id TEXT PRIMARY KEY NOT NULL REFERENCES requests(id),
                delivery TEXT NOT NULL DEFAULT 'pending'
                    CHECK (delivery IN ('pending', 'claimed', 'queued', 'failed', 'interrupted'))
            ) STRICT;
            CREATE INDEX codex_notices_pending ON codex_notices(request_id) WHERE delivery = 'pending';
            PRAGMA user_version=3;
            """)
    }

    private static func addGrantColumns(_ database: SQLiteDatabase) throws {
        try database.execute("""
            ALTER TABLE approval_rules ADD COLUMN grant_digest BLOB;
            CREATE UNIQUE INDEX approval_rules_grant ON approval_rules(grant_digest) WHERE grant_digest IS NOT NULL;
            ALTER TABLE requests ADD COLUMN grant_seed_digest BLOB;
            CREATE UNIQUE INDEX requests_grant_seeds ON requests(grant_seed_digest) WHERE grant_seed_digest IS NOT NULL;
            CREATE INDEX requests_grant_attempts ON requests(approval_rule) WHERE state IN ('approved','running');
            DROP INDEX approval_rules_binding;
            CREATE INDEX approval_rules_binding ON approval_rules(binding, revision) WHERE grant_digest IS NULL;
            PRAGMA user_version=7;
            """)
    }
}

private extension ScoreKind {
    var columnPrefix: String {
        switch self {
        case .automatic: "automatic_score"
        case .secondOpinion: "score"
        }
    }
}

private struct StoredSubmission: Codable {
    let arguments: [String]
    let directory: String
    let effectiveDirectory: String?
    let reason: String
    let codexThreadID: UUID?
    let codexEnvironment: CodexRoutingEnvironment?
    let directoryIdentity: WorkingDirectoryIdentity
    let approvalSession: ApprovalSession?
    let command: String?
    let grantMode: GrantMode?
    let grantHandleDigest: Data?
    let automaticMatch: Bool?
    let executable: PinnedExecutable?
    let origin: CommandOrigin?
    let interactive: Bool?

    var isAutomaticMatch: Bool { automaticMatch == true }

    init(
        _ request: SubmitRequest, identity: WorkingDirectoryIdentity, effectiveDirectory: String?,
        executable: PinnedExecutable, origin: CommandOrigin
    ) {
        self.grantMode = request.grantMode
        self.interactive = request.interactive == true ? true : nil
        self.grantHandleDigest = request.grantHandle.map(RequestReceipt.digest)
        self.command = request.command
        self.automaticMatch = request.binding == nil
        self.executable = executable
        self.origin = origin
        self.arguments = request.arguments
        self.directory = request.directory
        self.effectiveDirectory = effectiveDirectory
        self.reason = request.reason
        self.codexThreadID = request.codexThreadID
        self.codexEnvironment = request.codexEnvironment
        self.approvalSession = ApprovalSession(threadID: request.codexThreadID, key: request.sessionKey)
        self.directoryIdentity = identity
    }

    func matches(_ request: SubmitRequest) -> Bool {
        (interactive == true) == (request.interactive == true)
            && grantMode == request.grantMode && grantHandleDigest == request.grantHandle.map(RequestReceipt.digest)
            && command.map { Data($0.utf8) } == request.command.map { Data($0.utf8) }
            && directory.utf8.elementsEqual(request.directory.utf8)
            && reason.utf8.elementsEqual(request.reason.utf8)
            && approvalSession == ApprovalSession(threadID: request.codexThreadID, key: request.sessionKey)
            && codexThreadID == request.codexThreadID
            && codexEnvironment == request.codexEnvironment
            && arguments.count == request.arguments.count
            && zip(arguments, request.arguments).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    func snapshot(id: UUID, binding: BindingVersion, submittedAt: Date) -> RequestSnapshot {
        let program = executable ?? binding.definition.primaryExecutable
        return RequestSnapshot(
            id: id, binding: binding, executable: program, origin: origin ?? .primary,
            startedAs: program.startName(for: command), arguments: arguments, directory: directory,
            effectiveDirectory: effectiveDirectory, reason: reason, codexThreadID: codexThreadID,
            workingDirectoryIdentity: directoryIdentity, submittedAt: submittedAt, grantMode: grantMode,
            grantHandleDigest: grantHandleDigest, approvalSession: approvalSession, interactive: interactive == true
        )
    }
}

public extension BindingSummary {
    static func validateDescription(_ description: String) throws {
        guard validText(description, limit: 2048) else {
            throw RequestStoreError.invalidBinding("Enter an agent-visible description within 2 KiB.")
        }
    }
}

private func validate(_ binding: BindingDefinition) throws {
    guard validBindingID(binding.id) else {
        throw RequestStoreError.invalidBinding("Use 1–64 ASCII letters, numbers, dots, dashes or underscores for the binding ID.")
    }
    guard absolutePath(binding.executable), validSHA256(binding.executableSHA256) else {
        throw RequestStoreError.invalidBinding("Use an absolute executable path and its lowercase SHA-256 digest.")
    }
    guard validText(binding.credential.keychainAccount, limit: 256),
          validEnvironmentVariable(binding.credential.environmentVariable) else {
        throw RequestStoreError.invalidBinding("Use a nonempty Keychain account and a valid environment variable name.")
    }
    guard binding.attachedExecutables.count <= BindingDefinition.attachedExecutableLimit,
          binding.attachedExecutables.allSatisfy({ absolutePath($0.path) && validSHA256($0.sha256) }) else {
        throw RequestStoreError.invalidBinding(
            "Attach at most \(BindingDefinition.attachedExecutableLimit) executables, each by absolute path with its lowercase SHA-256 digest."
        )
    }
    let names = ([binding.primaryExecutable] + binding.attachedExecutables).map(\.name)
    guard Set(names).count == names.count else {
        throw RequestStoreError.invalidBinding("Each command in a binding needs a different file name.")
    }
}

private func validate(_ request: SubmitRequest) throws {
    if request.interactive == true, request.grantMode != nil || request.grantHandle != nil {
        throw RequestStoreError.invalidRequest("Interactive commands require one-time review and cannot request or reuse grants.")
    }
    if let handle = request.grantHandle {
        guard RequestReceipt.isValid(handle),
              handle != request.receipt else { throw RequestStoreError.invalidRequest("Invalid grant handle.") }
    } else if request.grantMode != nil {
        throw RequestStoreError.invalidRequest("A grant request requires a private handle.")
    }
    if case .duration(let seconds) = request.grantMode, !(1 ... Int(Int32.max)).contains(seconds) {
        throw RequestStoreError.invalidRequest("Invalid grant duration.")
    }
    guard RequestReceipt.isValid(request.receipt) else { throw RequestStoreError.invalidReceipt }
    guard request.binding != nil || request.command != nil else {
        throw RequestStoreError.invalidRequest("Name a binding, a command, or both.")
    }
    if let binding = request.binding, !validBindingID(binding) {
        throw RequestStoreError.invalidRequest("Invalid binding ID.")
    }
    if let command = request.command, !validCommand(command) {
        throw RequestStoreError.invalidRequest("Give the command as a file name or an absolute path.")
    }
    guard absolutePath(request.directory) else {
        throw RequestStoreError.invalidRequest("The working directory must be an absolute path.")
    }
    guard validText(request.reason, limit: StagefrightLimits.reasonBytes) else {
        throw RequestStoreError.invalidRequest("A nonempty reason within the size limit is required.")
    }
    if let key = request.sessionKey, request.codexThreadID == nil || !RequestReceipt.isValid(key) {
        throw RequestStoreError.invalidRequest("Invalid session key or missing thread ID.")
    }
    if let context = request.codexEnvironment {
        guard request.codexThreadID != nil, absolutePath(context.home), absolutePath(context.codexHome) else {
            throw RequestStoreError.invalidRequest("Invalid Codex routing context.")
        }
    }
    guard request.arguments.count <= StagefrightLimits.argumentCount,
          request.arguments.allSatisfy({ !$0.utf8.contains(0) }),
          request.arguments.map(\.utf8.count).reduce(0, +) <= StagefrightLimits.argumentBytes else {
        throw RequestStoreError.invalidRequest("The arguments exceed the size limit or contain a NUL.")
    }
}

private func asciiLetter(_ byte: UInt8) -> Bool {
    (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
}

private func validBindingID(_ id: String) -> Bool {
    (1 ... 64).contains(id.utf8.count) && id.utf8.allSatisfy {
        asciiLetter($0) || (48 ... 57).contains($0) || [45, 46, 95].contains($0)
    }
}

private func validEnvironmentVariable(_ name: String) -> Bool {
    guard let first = name.utf8.first, name.utf8.count <= 256, asciiLetter(first) || first == 95 else { return false }
    return name.utf8.dropFirst().allSatisfy { asciiLetter($0) || (48 ... 57).contains($0) || $0 == 95 }
}

private func validText(_ value: String, limit: Int) -> Bool {
    value.utf8.count <= limit && !value.utf8.contains(0) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

private func validCommand(_ command: String) -> Bool {
    if command.hasPrefix("/") { return absolutePath(command) }
    return (1 ... 255).contains(command.utf8.count) && !command.utf8.contains(0) && !command.utf8.contains(47)
        && command != "." && command != ".."
}

private func validSHA256(_ digest: String) -> Bool {
    RequestReceipt.isValid(digest)
}

private func absolutePath(_ path: String) -> Bool {
    path.utf8.first == 47 && path.utf8.count <= StagefrightLimits.directoryBytes && !path.utf8.contains(0)
}
