import Foundation
import SQLite3

// Contacts-style local people directory, multi-value contact fields (emails, phones,
// aliases), N:1 speaker profile linkage, and N-way batch merge/undo.
//
// Everything here is strictly local-only: none of these tables enter CloudKit,
// SyncTextRecord, telemetry, exports, or LLM prompts.

extension DictationStore {
    static let activeMeetingPersonVisibilitySQL = """
        (
            EXISTS (
                SELECT 1 FROM meeting_participants p
                JOIN meetings m ON m.id = p.meeting_id
                WHERE p.person_id = person.id
                  AND p.is_suppressed = 0
                  AND m.deleted_at IS NULL
            )
            OR EXISTS (
                SELECT 1 FROM speaker_profiles sp
                WHERE sp.person_id = person.id
                  AND (
                      EXISTS (SELECT 1 FROM speaker_voiceprints v WHERE v.profile_id = sp.id)
                      OR EXISTS (
                          SELECT 1 FROM meeting_speakers ms
                          JOIN meetings m ON m.id = ms.meeting_id
                          WHERE ms.profile_id = sp.id AND m.deleted_at IS NULL
                      )
                  )
            )
        )
        """

    // MARK: Validation & Normalization

    /// Returns true if `scalar` is an unsupported C0/C1 control, newline, NUL, or BiDi
    /// override/isolate scalar. Preserves Unicode format characters like ZWJ/ZWNJ used in
    /// emoji sequences and Persian/Indic scripts.
    public static func isUnsupportedControlScalar(_ scalar: UnicodeScalar) -> Bool {
        scalar.value < 0x20
            || (0x7F...0x9F).contains(scalar.value)
            || CharacterSet.newlines.contains(scalar)
            || (0x202A...0x202E).contains(scalar.value)
            || (0x2066...0x2069).contains(scalar.value)
    }

    public static func stripUnsupportedControlScalars(_ raw: String, maxBytes: Int = 256) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if scalar == "\t" || CharacterSet.newlines.contains(scalar) {
                scalars.append(" ")
            } else if !isUnsupportedControlScalar(scalar) {
                scalars.append(scalar)
            }
        }
        let filtered = String(scalars)
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard filtered.utf8.count > maxBytes else { return filtered }
        var result = ""
        var byteCount = 0
        for character in filtered {
            let charBytes = character.utf8.count
            if byteCount + charBytes > maxBytes { break }
            result.append(character)
            byteCount += charBytes
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func sanitizePersonField(_ raw: String, maxBytes: Int = 256) throws -> String {
        guard !raw.utf8.contains(0) else {
            throw DictationStoreError.invalidPersonField("Value contains an invalid character.")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else {
            throw DictationStoreError.invalidPersonField("Value must be between 1 and \(maxBytes) bytes.")
        }
        for scalar in trimmed.unicodeScalars where isUnsupportedControlScalar(scalar) {
            throw DictationStoreError.invalidPersonField("Value contains unsupported control characters.")
        }
        return trimmed
    }

    public static func sanitizeOptionalLabel(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        return try sanitizePersonField(trimmed, maxBytes: 48)
    }

    public static func normalizeEmailAddress(_ raw: String, requireDotInDomain: Bool = true) throws -> String {
        let cleaned = try sanitizePersonField(raw, maxBytes: 254).lowercased()
        let parts = cleaned.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              (!requireDotInDomain || parts[1].contains(".")),
              !cleaned.contains(":"),
              !cleaned.contains("?"),
              !cleaned.contains("#"),
              !cleaned.contains("/"),
              !cleaned.contains(where: \.isWhitespace) else {
            throw DictationStoreError.invalidPersonField("Enter a valid email address.")
        }
        return cleaned
    }

    public static func normalizePhoneNumber(_ raw: String) -> (normalized: String, display: String)? {
        guard let display = try? sanitizePersonField(raw, maxBytes: 64) else { return nil }
        let hasLeadingPlus = display.hasPrefix("+")
        let digits = String(display.unicodeScalars.filter { $0.value >= 48 && $0.value <= 57 })
        guard digits.count >= 4, digits.count <= 18 else { return nil }
        let normalized = hasLeadingPlus ? "+\(digits)" : digits
        return (normalized: normalized, display: display)
    }

    public static func isPhoneFallbackDisplayName(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.rangeOfCharacter(from: .letters) != nil { return false }
        let digits = trimmed.unicodeScalars.filter { $0.value >= 48 && $0.value <= 57 }.count
        return digits >= 4
    }

    /// Shared FTS5 query sanitizer for people search. Rejects embedded NULs, drops
    /// punctuation-only tokens so `AND` never fails on symbols like `—` or `(`,
    /// and quotes every token with prefix matching.
    public static func peopleFTSMatchQuery(for raw: String) -> String? {
        guard !raw.utf8.contains(0) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512 else { return nil }
        let rawTokens = trimmed.split(whereSeparator: \.isWhitespace)
        var terms: [String] = []
        terms.reserveCapacity(rawTokens.count)
        for token in rawTokens {
            let tokenString = String(token)
            let hasAlnum = tokenString.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
            guard hasAlnum else { continue }
            let escaped = tokenString.replacingOccurrences(of: "\"", with: "\"\"", options: .literal)
            terms.append("\"\(escaped)\"*")
        }
        guard !terms.isEmpty else { return nil }
        return terms.joined(separator: " AND ")
    }

    // MARK: Schema Migration

    func migrateMeetingPeopleContactsAndSpeakers(db: OpaquePointer?) throws {
        guard !readOnly else { return }

        try addColumnIfMissing(table: "speaker_profiles", column: "person_id", definition: "TEXT REFERENCES meeting_people(id) ON DELETE SET NULL", db: db)

        try exec("""
            CREATE INDEX IF NOT EXISTS idx_meeting_people_merged_into ON meeting_people(merged_into_id);
            CREATE INDEX IF NOT EXISTS idx_meeting_people_merges_batch ON meeting_people_merges(batch_id, undone);
            CREATE INDEX IF NOT EXISTS idx_speaker_profiles_person ON speaker_profiles(person_id) WHERE person_id IS NOT NULL;

            CREATE TABLE IF NOT EXISTS meeting_person_phones (
                person_id TEXT NOT NULL REFERENCES meeting_people(id) ON DELETE CASCADE,
                normalized_phone TEXT NOT NULL,
                display_phone TEXT NOT NULL,
                label TEXT,
                source_identifier TEXT NOT NULL,
                PRIMARY KEY(person_id, normalized_phone, source_identifier)
            );
            CREATE INDEX IF NOT EXISTS idx_meeting_person_phones_norm ON meeting_person_phones(normalized_phone, person_id);

            CREATE TABLE IF NOT EXISTS meeting_person_aliases (
                person_id TEXT NOT NULL REFERENCES meeting_people(id) ON DELETE CASCADE,
                alias TEXT NOT NULL COLLATE NOCASE,
                source_identifier TEXT NOT NULL,
                PRIMARY KEY(person_id, alias, source_identifier)
            );
            CREATE INDEX IF NOT EXISTS idx_meeting_person_aliases_alias ON meeting_person_aliases(alias COLLATE NOCASE, person_id);

            CREATE TABLE IF NOT EXISTS meeting_people_merge_batches (
                batch_id TEXT PRIMARY KEY,
                target_id TEXT NOT NULL,
                previous_target_name TEXT NOT NULL,
                previous_target_name_is_manual INTEGER NOT NULL DEFAULT 0,
                applied_canonical_name TEXT NOT NULL,
                mode TEXT NOT NULL DEFAULT 'manual',
                created_at REAL NOT NULL,
                undone INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_meeting_people_merge_batches_active
                ON meeting_people_merge_batches(undone, created_at);

            CREATE TABLE IF NOT EXISTS meeting_people_merge_phones (
                merge_id TEXT NOT NULL,
                normalized_phone TEXT NOT NULL,
                display_phone TEXT NOT NULL,
                label TEXT,
                source_identifier TEXT NOT NULL,
                target_had INTEGER NOT NULL,
                PRIMARY KEY(merge_id, normalized_phone, source_identifier)
            );

            CREATE TABLE IF NOT EXISTS meeting_people_merge_aliases (
                merge_id TEXT NOT NULL,
                alias TEXT NOT NULL COLLATE NOCASE,
                source_identifier TEXT NOT NULL,
                target_had INTEGER NOT NULL,
                PRIMARY KEY(merge_id, alias, source_identifier)
            );

            CREATE TABLE IF NOT EXISTS meeting_people_merge_speaker_profiles (
                merge_id TEXT NOT NULL,
                profile_id INTEGER NOT NULL,
                PRIMARY KEY(merge_id, profile_id)
            );
            """, db: db)

        try MeetingChatSQL.transaction(db: db) {
            let backfilledMerged = try MeetingChatSQL.rows(
                "SELECT 1 FROM local_migrations WHERE identifier = 'meeting_people_merged_into_v1'",
                db: db
            ) { _ in true }.first ?? false
            if !backfilledMerged {
                try MeetingChatSQL.execute("""
                    UPDATE meeting_people
                    SET merged_into_id = (
                        SELECT m.target_id FROM meeting_people_merges m
                        WHERE m.source_id = meeting_people.id AND m.undone = 0
                        ORDER BY m.rowid DESC LIMIT 1
                    )
                    WHERE merged_into_id IS NULL
                      AND EXISTS (
                          SELECT 1 FROM meeting_people_merges m
                          WHERE m.source_id = meeting_people.id AND m.undone = 0
                      )
                    """, db: db)
                try MeetingChatSQL.execute(
                    "INSERT OR IGNORE INTO local_migrations VALUES('meeting_people_merged_into_v1', strftime('%s','now'))",
                    db: db
                )
            }

            // Link existing unlinked speaker_profiles to dedicated meeting_people rows.
            // Never auto-link by display_name to prevent silent namesake hijacking.
            let linkedSpeakers = try MeetingChatSQL.rows(
                "SELECT 1 FROM local_migrations WHERE identifier = 'speaker_profiles_person_link_v1'",
                db: db
            ) { _ in true }.first ?? false
            if !linkedSpeakers {
                let unlinked = try MeetingChatSQL.rows(
                    "SELECT id, name FROM speaker_profiles WHERE person_id IS NULL ORDER BY id",
                    db: db
                ) { (sqlite3_column_int64($0, 0), MeetingChatSQL.text($0, 1)) }
                for (profileID, name) in unlinked {
                    let personID = "person:\(UUID().uuidString)"
                    try MeetingChatSQL.execute(
                        "INSERT INTO meeting_people(id, display_name, display_name_is_manual) VALUES(?, ?, 1)",
                        [.text(personID), .text(name)],
                        db: db
                    )
                    try MeetingChatSQL.execute(
                        "UPDATE speaker_profiles SET person_id = ? WHERE id = ?",
                        [.text(personID), .integer(profileID)],
                        db: db
                    )
                }
                try MeetingChatSQL.execute(
                    "INSERT OR IGNORE INTO local_migrations VALUES('speaker_profiles_person_link_v1', strftime('%s','now'))",
                    db: db
                )
            }
        }

        try installMeetingPeopleSearchV2(db: db)
    }

    func addColumnIfMissing(table: String, column: String, definition: String, db: OpaquePointer?) throws {
        if sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN \(column) \(definition)", nil, nil, nil) != SQLITE_OK {
            let msg = String(cString: sqlite3_errmsg(db))
            if !msg.localizedCaseInsensitiveContains("duplicate column") {
                throw lastError(db)
            }
        }
    }

    /// Installs O(log N), VACUUM-safe FTS5 v2 backed by an explicit INTEGER PRIMARY KEY map table.
    func installMeetingPeopleSearchV2(db: OpaquePointer?) throws {
        guard !readOnly else { return }

        let emailsExpr = "COALESCE((SELECT group_concat(email, ' ') FROM meeting_person_emails WHERE person_id = %PID%), '')"
        let phonesExpr = """
            COALESCE((
                SELECT group_concat(
                    display_phone || ' ' || normalized_phone || ' ' || replace(normalized_phone, '+', '')
                    || CASE
                        WHEN length(replace(normalized_phone, '+', '')) = 11 AND substr(replace(normalized_phone, '+', ''), 1, 1) = '1'
                            THEN ' ' || substr(replace(normalized_phone, '+', ''), 2)
                        ELSE ''
                       END,
                    ' '
                )
                FROM meeting_person_phones WHERE person_id = %PID%
            ), '')
            """
        let aliasesExpr = "COALESCE((SELECT group_concat(alias, ' ') FROM meeting_person_aliases WHERE person_id = %PID%), '')"

        func updateColumnSQL(column: String, exprTemplate: String, pidExpr: String) -> String {
            let expr = exprTemplate.replacingOccurrences(of: "%PID%", with: pidExpr)
            return """
                UPDATE meeting_people_fts_v2
                SET \(column) = \(expr)
                WHERE rowid = (SELECT fts_rowid FROM meeting_people_fts_map WHERE person_id = \(pidExpr));
                """
        }

        try MeetingChatSQL.transaction(db: db) {
            try exec("""
                DROP TRIGGER IF EXISTS meeting_people_fts_insert;
                DROP TRIGGER IF EXISTS meeting_people_fts_update;
                DROP TRIGGER IF EXISTS meeting_people_fts_delete;
                DROP TRIGGER IF EXISTS meeting_people_fts_email_insert;
                DROP TRIGGER IF EXISTS meeting_people_fts_email_delete;
                DROP TABLE IF EXISTS meeting_people_fts;

                CREATE TABLE IF NOT EXISTS meeting_people_fts_map (
                    fts_rowid INTEGER PRIMARY KEY,
                    person_id TEXT NOT NULL UNIQUE REFERENCES meeting_people(id) ON DELETE CASCADE
                );

                CREATE VIRTUAL TABLE IF NOT EXISTS meeting_people_fts_v2
                USING fts5(name, emails, phones, aliases, tokenize='unicode61 remove_diacritics 2', prefix='2 3 4');

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_person_insert
                AFTER INSERT ON meeting_people BEGIN
                    INSERT OR IGNORE INTO meeting_people_fts_map(person_id) VALUES(NEW.id);
                    INSERT INTO meeting_people_fts_v2(rowid, name, emails, phones, aliases)
                    VALUES((SELECT fts_rowid FROM meeting_people_fts_map WHERE person_id = NEW.id), NEW.display_name, '', '', '');
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_person_update
                AFTER UPDATE OF display_name ON meeting_people BEGIN
                    UPDATE meeting_people_fts_v2
                    SET name = NEW.display_name
                    WHERE rowid = (SELECT fts_rowid FROM meeting_people_fts_map WHERE person_id = NEW.id);
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_person_delete
                BEFORE DELETE ON meeting_people BEGIN
                    DELETE FROM meeting_people_fts_v2
                    WHERE rowid = (SELECT fts_rowid FROM meeting_people_fts_map WHERE person_id = OLD.id);
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_email_insert
                AFTER INSERT ON meeting_person_emails BEGIN
                    \(updateColumnSQL(column: "emails", exprTemplate: emailsExpr, pidExpr: "NEW.person_id"))
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_email_update
                AFTER UPDATE ON meeting_person_emails BEGIN
                    \(updateColumnSQL(column: "emails", exprTemplate: emailsExpr, pidExpr: "OLD.person_id"))
                    \(updateColumnSQL(column: "emails", exprTemplate: emailsExpr, pidExpr: "NEW.person_id"))
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_email_delete
                AFTER DELETE ON meeting_person_emails BEGIN
                    \(updateColumnSQL(column: "emails", exprTemplate: emailsExpr, pidExpr: "OLD.person_id"))
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_phone_insert
                AFTER INSERT ON meeting_person_phones BEGIN
                    \(updateColumnSQL(column: "phones", exprTemplate: phonesExpr, pidExpr: "NEW.person_id"))
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_phone_update
                AFTER UPDATE ON meeting_person_phones BEGIN
                    \(updateColumnSQL(column: "phones", exprTemplate: phonesExpr, pidExpr: "OLD.person_id"))
                    \(updateColumnSQL(column: "phones", exprTemplate: phonesExpr, pidExpr: "NEW.person_id"))
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_phone_delete
                AFTER DELETE ON meeting_person_phones BEGIN
                    \(updateColumnSQL(column: "phones", exprTemplate: phonesExpr, pidExpr: "OLD.person_id"))
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_alias_insert
                AFTER INSERT ON meeting_person_aliases BEGIN
                    \(updateColumnSQL(column: "aliases", exprTemplate: aliasesExpr, pidExpr: "NEW.person_id"))
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_alias_update
                AFTER UPDATE ON meeting_person_aliases BEGIN
                    \(updateColumnSQL(column: "aliases", exprTemplate: aliasesExpr, pidExpr: "OLD.person_id"))
                    \(updateColumnSQL(column: "aliases", exprTemplate: aliasesExpr, pidExpr: "NEW.person_id"))
                END;

                CREATE TRIGGER IF NOT EXISTS meeting_people_fts_v2_alias_delete
                AFTER DELETE ON meeting_person_aliases BEGIN
                    \(updateColumnSQL(column: "aliases", exprTemplate: aliasesExpr, pidExpr: "OLD.person_id"))
                END;
                """, db: db)

            let seeded = try MeetingChatSQL.rows(
                "SELECT 1 FROM local_migrations WHERE identifier = 'meeting_people_fts_v2'",
                db: db
            ) { _ in true }.first ?? false
            if !seeded {
                try exec("""
                    DELETE FROM meeting_people_fts_v2;
                    INSERT OR IGNORE INTO meeting_people_fts_map(person_id)
                        SELECT id FROM meeting_people;
                    INSERT INTO meeting_people_fts_v2(rowid, name, emails, phones, aliases)
                        SELECT m.fts_rowid,
                               p.display_name,
                               \(emailsExpr.replacingOccurrences(of: "%PID%", with: "p.id")),
                               \(phonesExpr.replacingOccurrences(of: "%PID%", with: "p.id")),
                               \(aliasesExpr.replacingOccurrences(of: "%PID%", with: "p.id"))
                        FROM meeting_people p
                        JOIN meeting_people_fts_map m ON m.person_id = p.id;
                    INSERT OR IGNORE INTO local_migrations VALUES('meeting_people_fts_v2', strftime('%s','now'));
                    """, db: db)
            }
        }
    }

    // MARK: Unified People Directory & Detail Reads

    /// Single pre-aggregated CTE query returning unified Contacts-style summaries
    /// (participants + voiceprint speakers) without Cartesian join inflation.
    public func listMeetingPeople(matching query: String = "", limit: Int = 100) throws -> [MeetingPersonSummary] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var matchQuery: String?
        if !trimmed.isEmpty {
            guard let sanitized = Self.peopleFTSMatchQuery(for: trimmed) else { return [] }
            matchQuery = sanitized
        }

        let ftsJoin = matchQuery == nil ? "" : """
            JOIN meeting_people_fts_map ftsm ON ftsm.person_id = person.id
            JOIN meeting_people_fts_v2 ON meeting_people_fts_v2.rowid = ftsm.fts_rowid
            """
        let ftsPredicate = matchQuery == nil ? "" : "AND meeting_people_fts_v2 MATCH ?"

        let sql = """
            WITH visible AS (
                SELECT person.id, person.display_name
                FROM meeting_people person
                \(ftsJoin)
                WHERE person.merged_into_id IS NULL
                  AND \(Self.activeMeetingPersonVisibilitySQL)
                  \(ftsPredicate)
                ORDER BY person.display_name COLLATE NOCASE, person.id
                LIMIT ?
            ),
            email_agg AS (
                SELECT person_id,
                       MIN(email) AS primary_email,
                       COUNT(DISTINCT lower(email)) AS email_count
                FROM meeting_person_emails
                WHERE person_id IN (SELECT id FROM visible)
                GROUP BY person_id
            ),
            phone_agg AS (
                SELECT person_id,
                       COUNT(DISTINCT normalized_phone) AS phone_count
                FROM meeting_person_phones
                WHERE person_id IN (SELECT id FROM visible)
                GROUP BY person_id
            ),
            voice_agg AS (
                SELECT sp.person_id,
                       COUNT(v.id) AS voiceprint_count
                FROM speaker_profiles sp
                LEFT JOIN speaker_voiceprints v ON v.profile_id = sp.id
                WHERE sp.person_id IN (SELECT id FROM visible)
                GROUP BY sp.person_id
            ),
            meeting_union AS (
                SELECT p.person_id, p.meeting_id
                FROM meeting_participants p
                JOIN meetings m ON m.id = p.meeting_id
                WHERE p.person_id IN (SELECT id FROM visible)
                  AND p.is_suppressed = 0
                  AND m.deleted_at IS NULL
                UNION
                SELECT sp.person_id, ms.meeting_id
                FROM speaker_profiles sp
                JOIN meeting_speakers ms ON ms.profile_id = sp.id
                JOIN meetings m ON m.id = ms.meeting_id
                WHERE sp.person_id IN (SELECT id FROM visible)
                  AND m.deleted_at IS NULL
            ),
            meeting_agg AS (
                SELECT person_id, COUNT(DISTINCT meeting_id) AS meeting_count
                FROM meeting_union
                GROUP BY person_id
            )
            SELECT v.id,
                   v.display_name,
                   e.primary_email,
                   COALESCE(e.email_count, 0),
                   COALESCE(ph.phone_count, 0),
                   COALESCE(vp.voiceprint_count, 0),
                   COALESCE(mt.meeting_count, 0)
            FROM visible v
            LEFT JOIN email_agg e ON e.person_id = v.id
            LEFT JOIN phone_agg ph ON ph.person_id = v.id
            LEFT JOIN voice_agg vp ON vp.person_id = v.id
            LEFT JOIN meeting_agg mt ON mt.person_id = v.id
            ORDER BY v.display_name COLLATE NOCASE, v.id
            """

        var values: [MeetingChatSQL.Value] = []
        if let matchQuery { values.append(.text(matchQuery)) }
        values.append(.integer(Int64(max(1, min(limit, 500)))))

        return try MeetingChatSQL.rows(sql, values, db: db) { stmt in
            MeetingPersonSummary(
                id: MeetingChatSQL.text(stmt, 0),
                displayName: MeetingChatSQL.text(stmt, 1),
                primaryEmail: sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : MeetingChatSQL.text(stmt, 2),
                emailCount: Int(sqlite3_column_int64(stmt, 3)),
                phoneCount: Int(sqlite3_column_int64(stmt, 4)),
                voiceprintCount: Int(sqlite3_column_int64(stmt, 5)),
                meetingCount: Int(sqlite3_column_int64(stmt, 6))
            )
        }
    }

    public func meetingPersonDetail(id personID: String) throws -> MeetingPersonDetail? {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        return try loadMeetingPersonDetail(id: personID, db: db)
    }

    private func loadMeetingPersonDetail(id personID: String, db: OpaquePointer?) throws -> MeetingPersonDetail? {
        let header = try MeetingChatSQL.rows(
            "SELECT id, display_name FROM meeting_people WHERE id = ? AND merged_into_id IS NULL",
            [.text(personID)],
            db: db
        ) { (MeetingChatSQL.text($0, 0), MeetingChatSQL.text($0, 1)) }.first
        guard let (id, displayName) = header else { return nil }

        let emails = try MeetingChatSQL.rows(
            """
            SELECT email, label, source_identifier
            FROM meeting_person_emails
            WHERE person_id = ?
            ORDER BY email COLLATE NOCASE, source_identifier
            """,
            [.text(id)],
            db: db
        ) { stmt in
            MeetingPersonEmail(
                email: MeetingChatSQL.text(stmt, 0),
                label: sqlite3_column_type(stmt, 1) == SQLITE_NULL ? nil : MeetingChatSQL.text(stmt, 1),
                sourceIdentifier: MeetingChatSQL.text(stmt, 2)
            )
        }

        let phones = try MeetingChatSQL.rows(
            """
            SELECT normalized_phone, display_phone, label, source_identifier
            FROM meeting_person_phones
            WHERE person_id = ?
            ORDER BY display_phone COLLATE NOCASE, source_identifier
            """,
            [.text(id)],
            db: db
        ) { stmt in
            MeetingPersonPhone(
                normalizedPhone: MeetingChatSQL.text(stmt, 0),
                displayPhone: MeetingChatSQL.text(stmt, 1),
                label: sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : MeetingChatSQL.text(stmt, 2),
                sourceIdentifier: MeetingChatSQL.text(stmt, 3)
            )
        }

        let aliases = try MeetingChatSQL.rows(
            """
            SELECT alias, source_identifier
            FROM meeting_person_aliases
            WHERE person_id = ?
            ORDER BY alias COLLATE NOCASE, source_identifier
            """,
            [.text(id)],
            db: db
        ) { stmt in
            MeetingPersonAlias(
                alias: MeetingChatSQL.text(stmt, 0),
                sourceIdentifier: MeetingChatSQL.text(stmt, 1)
            )
        }

        let speakerProfiles = try MeetingChatSQL.rows(
            """
            SELECT sp.id, sp.name,
                   (SELECT COUNT(*) FROM speaker_voiceprints v WHERE v.profile_id = sp.id),
                   (SELECT COUNT(DISTINCT ms.meeting_id) FROM meeting_speakers ms
                    JOIN meetings m ON m.id = ms.meeting_id
                    WHERE ms.profile_id = sp.id AND m.deleted_at IS NULL)
            FROM speaker_profiles sp
            WHERE sp.person_id = ?
            ORDER BY sp.name COLLATE NOCASE, sp.id
            """,
            [.text(id)],
            db: db
        ) { stmt in
            SpeakerProfileSummary(
                id: sqlite3_column_int64(stmt, 0),
                name: MeetingChatSQL.text(stmt, 1),
                voiceprintCount: Int(sqlite3_column_int64(stmt, 2)),
                meetingCount: Int(sqlite3_column_int64(stmt, 3))
            )
        }

        let meetingCount = try MeetingChatSQL.rows(
            """
            SELECT COUNT(*) FROM (
                SELECT p.meeting_id FROM meeting_participants p
                JOIN meetings m ON m.id = p.meeting_id
                WHERE p.person_id = ? AND p.is_suppressed = 0 AND m.deleted_at IS NULL
                UNION
                SELECT ms.meeting_id FROM meeting_speakers ms
                JOIN speaker_profiles sp ON sp.id = ms.profile_id
                JOIN meetings m ON m.id = ms.meeting_id
                WHERE sp.person_id = ? AND m.deleted_at IS NULL
            )
            """,
            [.text(id), .text(id)],
            db: db
        ) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0

        let identifiers = try MeetingChatSQL.rows(
            "SELECT identifier FROM meeting_person_identifiers WHERE person_id = ? ORDER BY identifier",
            [.text(id)],
            db: db
        ) { MeetingChatSQL.text($0, 0) }

        return MeetingPersonDetail(
            id: id,
            displayName: displayName,
            emails: emails,
            phones: phones,
            aliases: aliases,
            speakerProfiles: speakerProfiles,
            totalVoiceprintCount: speakerProfiles.reduce(0) { $0 + $1.voiceprintCount },
            meetingCount: meetingCount,
            identifiers: identifiers
        )
    }

    // MARK: Contacts-Style Field CRUD

    public func updateMeetingPersonDisplayName(id personID: String, name rawName: String) throws {
        let name = try Self.sanitizePersonField(rawName, maxBytes: 256)
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            let exists = try MeetingChatSQL.rows(
                "SELECT 1 FROM meeting_people WHERE id = ? AND merged_into_id IS NULL",
                [.text(personID)],
                db: db
            ) { _ in true }.first ?? false
            guard exists else { throw DictationStoreError.personNotFound }
            try MeetingChatSQL.execute(
                "UPDATE meeting_people SET display_name = ?, display_name_is_manual = 1 WHERE id = ?",
                [.text(name), .text(personID)],
                db: db
            )
        }
    }

    public func addMeetingPersonEmail(personID: String, email rawEmail: String, label rawLabel: String? = nil) throws {
        let email = try Self.normalizeEmailAddress(rawEmail)
        let label = try Self.sanitizeOptionalLabel(rawLabel)
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            let exists = try MeetingChatSQL.rows(
                "SELECT 1 FROM meeting_people WHERE id = ? AND merged_into_id IS NULL",
                [.text(personID)],
                db: db
            ) { _ in true }.first ?? false
            guard exists else { throw DictationStoreError.personNotFound }
            try MeetingChatSQL.execute(
                """
                INSERT INTO meeting_person_emails(person_id, email, source_identifier, label)
                VALUES(?, ?, 'manual', ?)
                ON CONFLICT(person_id, email, source_identifier) DO UPDATE SET label = excluded.label
                """,
                [.text(personID), .text(email), label.map { .text($0) } ?? .null],
                db: db
            )
            // Claim unclaimed `email:<addr>` so future calendar invites route directly here.
            // If another active person already owns it, leave ownership untouched so duplicate
            // review can prompt for an explicit merge instead of silently stealing it.
            let emailIdentifier = "email:\(email)"
            let owner = try MeetingChatSQL.rows(
                """
                SELECT i.person_id, p.merged_into_id
                FROM meeting_person_identifiers i
                JOIN meeting_people p ON p.id = i.person_id
                WHERE i.identifier = ?
                """,
                [.text(emailIdentifier)],
                db: db
            ) { (MeetingChatSQL.text($0, 0), sqlite3_column_type($0, 1) == SQLITE_NULL ? nil : MeetingChatSQL.text($0, 1)) }.first
            if owner == nil {
                try MeetingChatSQL.execute(
                    "INSERT OR IGNORE INTO meeting_person_identifiers(identifier, person_id) VALUES(?, ?)",
                    [.text(emailIdentifier), .text(personID)],
                    db: db
                )
            }
        }
    }

    public func removeMeetingPersonEmail(personID: String, email rawEmail: String, sourceIdentifier: String) throws {
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            try MeetingChatSQL.execute(
                "DELETE FROM meeting_person_emails WHERE person_id = ? AND email = ? COLLATE NOCASE AND source_identifier = ?",
                [.text(personID), .text(email), .text(sourceIdentifier)],
                db: db
            )
            if sourceIdentifier == "manual" {
                let remaining = try MeetingChatSQL.rows(
                    "SELECT 1 FROM meeting_person_emails WHERE person_id = ? AND email = ? COLLATE NOCASE LIMIT 1",
                    [.text(personID), .text(email)],
                    db: db
                ) { _ in true }.first ?? false
                let emailIdentifier = "email:\(email)"
                let usedInMeeting = try MeetingChatSQL.rows(
                    "SELECT 1 FROM meeting_participants WHERE person_id = ? AND participant_identifier = ? LIMIT 1",
                    [.text(personID), .text(emailIdentifier)],
                    db: db
                ) { _ in true }.first ?? false
                if !remaining && !usedInMeeting {
                    try MeetingChatSQL.execute(
                        "DELETE FROM meeting_person_identifiers WHERE person_id = ? AND identifier = ?",
                        [.text(personID), .text(emailIdentifier)],
                        db: db
                    )
                }
            }
        }
    }

    public func addMeetingPersonPhone(personID: String, phone rawPhone: String, label rawLabel: String? = nil) throws {
        guard let parsed = Self.normalizePhoneNumber(rawPhone) else {
            throw DictationStoreError.invalidPersonField("Enter a valid phone number.")
        }
        let label = try Self.sanitizeOptionalLabel(rawLabel)
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            let exists = try MeetingChatSQL.rows(
                "SELECT 1 FROM meeting_people WHERE id = ? AND merged_into_id IS NULL",
                [.text(personID)],
                db: db
            ) { _ in true }.first ?? false
            guard exists else { throw DictationStoreError.personNotFound }
            try MeetingChatSQL.execute(
                """
                INSERT INTO meeting_person_phones(person_id, normalized_phone, display_phone, label, source_identifier)
                VALUES(?, ?, ?, ?, 'manual')
                ON CONFLICT(person_id, normalized_phone, source_identifier)
                DO UPDATE SET display_phone = excluded.display_phone, label = excluded.label
                """,
                [.text(personID), .text(parsed.normalized), .text(parsed.display), label.map { .text($0) } ?? .null],
                db: db
            )
        }
    }

    public func removeMeetingPersonPhone(personID: String, normalizedPhone: String, sourceIdentifier: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            try MeetingChatSQL.execute(
                "DELETE FROM meeting_person_phones WHERE person_id = ? AND normalized_phone = ? AND source_identifier = ?",
                [.text(personID), .text(normalizedPhone), .text(sourceIdentifier)],
                db: db
            )
        }
    }

    public func addMeetingPersonAlias(personID: String, alias rawAlias: String) throws {
        let alias = try Self.sanitizePersonField(rawAlias, maxBytes: 256)
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            let exists = try MeetingChatSQL.rows(
                "SELECT 1 FROM meeting_people WHERE id = ? AND merged_into_id IS NULL",
                [.text(personID)],
                db: db
            ) { _ in true }.first ?? false
            guard exists else { throw DictationStoreError.personNotFound }
            try MeetingChatSQL.execute(
                "INSERT OR IGNORE INTO meeting_person_aliases(person_id, alias, source_identifier) VALUES(?, ?, 'manual')",
                [.text(personID), .text(alias)],
                db: db
            )
        }
    }

    public func removeMeetingPersonAlias(personID: String, alias: String, sourceIdentifier: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            try MeetingChatSQL.execute(
                "DELETE FROM meeting_person_aliases WHERE person_id = ? AND alias = ? COLLATE NOCASE AND source_identifier = ?",
                [.text(personID), .text(alias), .text(sourceIdentifier)],
                db: db
            )
        }
    }

    // MARK: N:1 Voiceprint Erasure

    /// Deletes all saved biometric voiceprints across every `speaker_profiles` row linked
    /// to `personID`, keeping the person card and meeting history intact.
    public func forgetPersonVoiceprints(personID: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            try MeetingChatSQL.execute(
                "DELETE FROM speaker_voiceprints WHERE profile_id IN (SELECT id FROM speaker_profiles WHERE person_id = ?)",
                [.text(personID)],
                db: db
            )
        }
    }

    /// Destructively deletes all `speaker_profiles` (and cascading `speaker_voiceprints`)
    /// linked to `personID`. Names already written into transcripts stay.
    public func deletePersonVoiceProfiles(personID: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            try MeetingChatSQL.execute(
                "DELETE FROM speaker_profiles WHERE person_id = ?",
                [.text(personID)],
                db: db
            )
        }
    }

    // MARK: Richest-Contact Target & Canonical Label Recommendation

    private static func displayNameTier(for name: String, hasAppleContact: Bool) -> Int {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        if trimmed.contains("@") { return 1 }
        if isPhoneFallbackDisplayName(trimmed) { return 2 }
        if isReservedSpeakerName(trimmed) { return 0 }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        if words.count >= 2 { return hasAppleContact ? 6 : 5 }
        return hasAppleContact ? 4 : 3
    }

    public func recommendedMergePlan(for personIDs: [String]) throws -> MeetingPeopleMergeRecommendation {
        let uniqueIDs = Array(NSOrderedSet(array: personIDs)).compactMap { $0 as? String }
        guard uniqueIDs.count >= 2 else { throw DictationStoreError.invalidPeopleMerge }
        let db = try openDatabase()
        defer { sqlite3_close(db) }

        var details: [MeetingPersonDetail] = []
        details.reserveCapacity(uniqueIDs.count)
        for id in uniqueIDs {
            guard let detail = try loadMeetingPersonDetail(id: id, db: db) else {
                throw DictationStoreError.invalidPeopleMerge
            }
            details.append(detail)
        }

        func targetRank(_ detail: MeetingPersonDetail) -> (Int, Int, Int, Int, Int, Int, String) {
            let hasContact = detail.identifiers.contains { $0.hasPrefix("contact:") } ? 1 : 0
            let hasSpeaker = detail.speakerProfiles.isEmpty ? 0 : 1
            let voiceprints = detail.totalVoiceprintCount
            let richness = Set(detail.emails.map { $0.email.lowercased() }).count
                + Set(detail.phones.map(\.normalizedPhone)).count
                + Set(detail.aliases.map { $0.alias.lowercased() }).count
            let meetings = detail.meetingCount
            let nameTier = Self.displayNameTier(for: detail.displayName, hasAppleContact: hasContact == 1)
            return (hasContact, hasSpeaker, voiceprints, richness, meetings, nameTier, detail.id)
        }

        let ordered = details.sorted { lhs, rhs in
            let l = targetRank(lhs), r = targetRank(rhs)
            if l.0 != r.0 { return l.0 > r.0 }
            if l.1 != r.1 { return l.1 > r.1 }
            if l.2 != r.2 { return l.2 > r.2 }
            if l.3 != r.3 { return l.3 > r.3 }
            if l.4 != r.4 { return l.4 > r.4 }
            if l.5 != r.5 { return l.5 > r.5 }
            return l.6 < r.6
        }

        let target = ordered[0]
        let bestLabelCandidate = ordered.max { lhs, rhs in
            let lHasContact = lhs.identifiers.contains { $0.hasPrefix("contact:") }
            let rHasContact = rhs.identifiers.contains { $0.hasPrefix("contact:") }
            let lTier = Self.displayNameTier(for: lhs.displayName, hasAppleContact: lHasContact)
            let rTier = Self.displayNameTier(for: rhs.displayName, hasAppleContact: rHasContact)
            if lTier != rTier { return lTier < rTier }
            // Prefer the richer candidate (earlier in `ordered`) on tie.
            let lIndex = ordered.firstIndex(where: { $0.id == lhs.id }) ?? Int.max
            let rIndex = ordered.firstIndex(where: { $0.id == rhs.id }) ?? Int.max
            return lIndex > rIndex
        } ?? target

        let sanitizedCanonical = Self.stripUnsupportedControlScalars(bestLabelCandidate.displayName, maxBytes: 256)
        return MeetingPeopleMergeRecommendation(
            targetID: target.id,
            canonicalDisplayName: sanitizedCanonical.isEmpty ? target.displayName : sanitizedCanonical
        )
    }

    // MARK: N-Way / 3-Way Batch Merge & Undo

    /// Atomically merges 1..N `sourceIDs` into `targetID` with an optional canonical
    /// display name, journaling all moved associations and N:1 speaker profile pointers
    /// under a single undoable batch.
    @discardableResult
    public func mergeMeetingPeople(
        targetID: String,
        sourceIDs rawSourceIDs: [String],
        canonicalDisplayName rawCanonicalName: String? = nil,
        requireEvidence: Bool = false
    ) throws -> String {
        let sourceIDs = Array(NSOrderedSet(array: rawSourceIDs)).compactMap { $0 as? String }
        guard !sourceIDs.isEmpty, !sourceIDs.contains(targetID) else {
            throw DictationStoreError.invalidPeopleMerge
        }
        let validatedCanonicalName: String?
        if let rawCanonicalName {
            validatedCanonicalName = try Self.sanitizePersonField(rawCanonicalName, maxBytes: 256)
        } else {
            validatedCanonicalName = nil
        }

        let db = try openDatabase()
        defer { sqlite3_close(db) }
        var createdBatchID = ""
        try MeetingChatSQL.transaction(db: db) {
            let allIDs = [targetID] + sourceIDs
            let placeholders = allIDs.map { _ in "?" }.joined(separator: ",")
            let rows = try MeetingChatSQL.rows(
                "SELECT id, display_name, display_name_is_manual, merged_into_id FROM meeting_people WHERE id IN (\(placeholders))",
                allIDs.map { .text($0) },
                db: db
            ) { stmt in
                (
                    id: MeetingChatSQL.text(stmt, 0),
                    name: MeetingChatSQL.text(stmt, 1),
                    isManual: sqlite3_column_int(stmt, 2),
                    mergedInto: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : MeetingChatSQL.text(stmt, 3)
                )
            }
            guard rows.count == allIDs.count,
                  rows.allSatisfy({ $0.mergedInto == nil }),
                  let targetRow = rows.first(where: { $0.id == targetID }) else {
                throw DictationStoreError.invalidPeopleMerge
            }
            let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })

            if requireEvidence {
                guard sourceIDs.count == 1, let sourceID = sourceIDs.first else {
                    throw DictationStoreError.invalidPeopleMerge
                }
                let evidence = try MeetingChatSQL.rows("""
                    SELECT 1 FROM meeting_person_emails a JOIN meeting_person_emails b
                      ON (a.email = b.email COLLATE NOCASE OR (a.source_identifier = b.source_identifier AND a.source_identifier LIKE 'contact:%'))
                    WHERE a.person_id = ? AND b.person_id = ? LIMIT 1
                    """, [.text(targetID), .text(sourceID)], db: db) { _ in true }.first ?? false
                let active = try MeetingChatSQL.rows("""
                    SELECT count(DISTINCT p.person_id) FROM meeting_participants p JOIN meetings m ON m.id = p.meeting_id
                    WHERE p.person_id IN (?, ?) AND p.is_suppressed = 0 AND m.deleted_at IS NULL
                    """, [.text(targetID), .text(sourceID)], db: db) { sqlite3_column_int($0, 0) }.first ?? 0
                guard evidence && active == 2 else { throw DictationStoreError.invalidPeopleMerge }
            }

            let now = Date().timeIntervalSince1970
            let batchID = UUID().uuidString
            createdBatchID = batchID
            let appliedCanonicalName = validatedCanonicalName ?? targetRow.name
            let mode = requireEvidence ? "evidence" : "manual"

            try MeetingChatSQL.execute(
                """
                INSERT INTO meeting_people_merge_batches(
                    batch_id, target_id, previous_target_name, previous_target_name_is_manual,
                    applied_canonical_name, mode, created_at, undone
                ) VALUES(?, ?, ?, ?, ?, ?, ?, 0)
                """,
                [
                    .text(batchID), .text(targetID), .text(targetRow.name),
                    .integer(Int64(targetRow.isManual)), .text(appliedCanonicalName),
                    .text(mode), .real(now)
                ],
                db: db
            )

            // Collect emails present across target + sources so raw email display names aren't duplicated as aliases.
            let knownEmails = Set(try MeetingChatSQL.rows(
                "SELECT DISTINCT lower(email) FROM meeting_person_emails WHERE person_id IN (\(placeholders))",
                allIDs.map { .text($0) },
                db: db
            ) { MeetingChatSQL.text($0, 0) })

            let mergeAliasSource = "merge:\(batchID)"
            var aliasCandidates: [String] = []
            if appliedCanonicalName.caseInsensitiveCompare(targetRow.name) != .orderedSame {
                aliasCandidates.append(targetRow.name)
            }

            for sourceID in sourceIDs {
                guard let sourceRow = byID[sourceID] else { throw DictationStoreError.invalidPeopleMerge }
                let legID = UUID().uuidString

                try MeetingChatSQL.execute(
                    """
                    INSERT INTO meeting_people_merges(id, target_id, source_id, target_name, source_name, created_at, undone, batch_id)
                    VALUES(?, ?, ?, ?, ?, ?, 0, ?)
                    """,
                    [.text(legID), .text(targetID), .text(sourceID), .text(appliedCanonicalName), .text(sourceRow.name), .real(now), .text(batchID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "INSERT INTO meeting_people_merge_identifiers(merge_id, identifier) SELECT ?, identifier FROM meeting_person_identifiers WHERE person_id = ?",
                    [.text(legID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "INSERT INTO meeting_people_merge_participants(merge_id, meeting_id, identifier) SELECT ?, meeting_id, participant_identifier FROM meeting_participants WHERE person_id = ?",
                    [.text(legID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    """
                    INSERT INTO meeting_people_merge_emails(merge_id, email, source_identifier, target_had, label)
                    SELECT ?, s.email, s.source_identifier,
                           EXISTS(SELECT 1 FROM meeting_person_emails t WHERE t.person_id = ? AND t.email = s.email COLLATE NOCASE AND t.source_identifier = s.source_identifier),
                           s.label
                    FROM meeting_person_emails s WHERE s.person_id = ?
                    """,
                    [.text(legID), .text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    """
                    INSERT INTO meeting_people_merge_phones(merge_id, normalized_phone, display_phone, label, source_identifier, target_had)
                    SELECT ?, s.normalized_phone, s.display_phone, s.label, s.source_identifier,
                           EXISTS(SELECT 1 FROM meeting_person_phones t WHERE t.person_id = ? AND t.normalized_phone = s.normalized_phone AND t.source_identifier = s.source_identifier)
                    FROM meeting_person_phones s WHERE s.person_id = ?
                    """,
                    [.text(legID), .text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    """
                    INSERT INTO meeting_people_merge_aliases(merge_id, alias, source_identifier, target_had)
                    SELECT ?, s.alias, s.source_identifier,
                           EXISTS(SELECT 1 FROM meeting_person_aliases t WHERE t.person_id = ? AND t.alias = s.alias COLLATE NOCASE AND t.source_identifier = s.source_identifier)
                    FROM meeting_person_aliases s WHERE s.person_id = ?
                    """,
                    [.text(legID), .text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "INSERT INTO meeting_people_merge_speaker_profiles(merge_id, profile_id) SELECT ?, id FROM speaker_profiles WHERE person_id = ?",
                    [.text(legID), .text(sourceID)],
                    db: db
                )

                try MeetingChatSQL.execute(
                    "UPDATE meeting_participants SET person_id = ? WHERE person_id = ?",
                    [.text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "UPDATE meeting_person_identifiers SET person_id = ? WHERE person_id = ?",
                    [.text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    """
                    INSERT OR IGNORE INTO meeting_person_emails(person_id, email, source_identifier, label)
                    SELECT ?, email, source_identifier, label FROM meeting_person_emails WHERE person_id = ?
                    """,
                    [.text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "DELETE FROM meeting_person_emails WHERE person_id = ?",
                    [.text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    """
                    INSERT OR IGNORE INTO meeting_person_phones(person_id, normalized_phone, display_phone, label, source_identifier)
                    SELECT ?, normalized_phone, display_phone, label, source_identifier FROM meeting_person_phones WHERE person_id = ?
                    """,
                    [.text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "DELETE FROM meeting_person_phones WHERE person_id = ?",
                    [.text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    """
                    INSERT OR IGNORE INTO meeting_person_aliases(person_id, alias, source_identifier)
                    SELECT ?, alias, source_identifier FROM meeting_person_aliases WHERE person_id = ?
                    """,
                    [.text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "DELETE FROM meeting_person_aliases WHERE person_id = ?",
                    [.text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "UPDATE speaker_profiles SET person_id = ? WHERE person_id = ?",
                    [.text(targetID), .text(sourceID)],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "UPDATE meeting_people SET merged_into_id = ? WHERE id = ?",
                    [.text(targetID), .text(sourceID)],
                    db: db
                )

                if appliedCanonicalName.caseInsensitiveCompare(sourceRow.name) != .orderedSame {
                    aliasCandidates.append(sourceRow.name)
                }
            }

            if let validatedCanonicalName {
                try MeetingChatSQL.execute(
                    "UPDATE meeting_people SET display_name = ?, display_name_is_manual = 1 WHERE id = ?",
                    [.text(validatedCanonicalName), .text(targetID)],
                    db: db
                )
            }

            for candidate in aliasCandidates {
                let sanitized = Self.stripUnsupportedControlScalars(candidate, maxBytes: 256)
                guard !sanitized.isEmpty,
                      !Self.isReservedSpeakerName(sanitized),
                      !knownEmails.contains(sanitized.lowercased()) else { continue }
                try MeetingChatSQL.execute(
                    "INSERT OR IGNORE INTO meeting_person_aliases(person_id, alias, source_identifier) VALUES(?, ?, ?)",
                    [.text(targetID), .text(sanitized), .text(mergeAliasSource)],
                    db: db
                )
            }
        }
        return createdBatchID
    }

    /// Lists active (non-undone) merges grouped by batch (legacy singleton legs appear as single-source entries).
    public func meetingPeopleMergeHistory(limit: Int = 100) throws -> [MeetingPeopleMerge] {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        let rows = try MeetingChatSQL.rows(
            """
            SELECT COALESCE(m.batch_id, m.id) AS entry_id,
                   COALESCE(b.applied_canonical_name, m.target_name) AS target_name,
                   m.source_name,
                   m.batch_id IS NOT NULL AS has_batch
            FROM meeting_people_merges m
            LEFT JOIN meeting_people_merge_batches b ON b.batch_id = m.batch_id
            WHERE m.undone = 0
            ORDER BY m.created_at DESC, m.rowid DESC
            LIMIT ?
            """,
            [.integer(Int64(max(1, min(limit * 10, 1000))))],
            db: db
        ) { stmt in
            (
                entryID: MeetingChatSQL.text(stmt, 0),
                targetName: MeetingChatSQL.text(stmt, 1),
                sourceName: MeetingChatSQL.text(stmt, 2),
                hasBatch: sqlite3_column_int(stmt, 3) != 0
            )
        }

        var orderedKeys: [String] = []
        var grouped: [String: (targetName: String, sources: [String], hasBatch: Bool)] = [:]
        for row in rows {
            if var existing = grouped[row.entryID] {
                existing.sources.append(row.sourceName)
                grouped[row.entryID] = existing
            } else {
                if orderedKeys.count >= max(1, min(limit, 100)) { break }
                orderedKeys.append(row.entryID)
                grouped[row.entryID] = (row.targetName, [row.sourceName], row.hasBatch)
            }
        }

        return orderedKeys.compactMap { key in
            guard let entry = grouped[key] else { return nil }
            let sources = entry.sources.reversed()
            let joined = sources.joined(separator: ", ")
            return MeetingPeopleMerge(
                id: key,
                targetName: entry.targetName,
                sourceName: joined,
                isBatch: entry.hasBatch && sources.count > 1
            )
        }
    }

    /// Reverses an entire merge batch (or a legacy singleton merge leg) atomically,
    /// enforcing LIFO/DAG order across all involved person IDs.
    public func undoMeetingPeopleMerge(id: String) throws {
        let db = try openDatabase()
        defer { sqlite3_close(db) }
        try MeetingChatSQL.transaction(db: db) {
            var batchRow = try loadMergeBatchHeader(batchID: id, db: db)

            let effectiveGroupID: String
            let legs: [(id: String, target: String, source: String, sequence: Int64)]
            if let batchRow {
                effectiveGroupID = batchRow.batchID
                legs = try MeetingChatSQL.rows(
                    "SELECT id, target_id, source_id, rowid FROM meeting_people_merges WHERE batch_id = ? AND undone = 0 ORDER BY rowid DESC",
                    [.text(batchRow.batchID)],
                    db: db
                ) { (MeetingChatSQL.text($0, 0), MeetingChatSQL.text($0, 1), MeetingChatSQL.text($0, 2), sqlite3_column_int64($0, 3)) }
            } else {
                let singleLeg = try MeetingChatSQL.rows(
                    "SELECT id, target_id, source_id, rowid, batch_id FROM meeting_people_merges WHERE id = ? AND undone = 0",
                    [.text(id)],
                    db: db
                ) { stmt in
                    (
                        id: MeetingChatSQL.text(stmt, 0),
                        target: MeetingChatSQL.text(stmt, 1),
                        source: MeetingChatSQL.text(stmt, 2),
                        sequence: sqlite3_column_int64(stmt, 3),
                        batchID: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : MeetingChatSQL.text(stmt, 4)
                    )
                }.first
                guard let leg = singleLeg else { throw DictationStoreError.invalidPeopleMerge }
                if let legBatchID = leg.batchID {
                    // Reject single-leg undo if part of a multi-source batch; for a 1-source batch,
                    // load its batch header so batch cleanup (aliases, target name, undone flag) runs.
                    let siblingCount = try MeetingChatSQL.rows(
                        "SELECT COUNT(*) FROM meeting_people_merges WHERE batch_id = ? AND undone = 0",
                        [.text(legBatchID)],
                        db: db
                    ) { sqlite3_column_int($0, 0) }.first ?? 0
                    if siblingCount > 1 {
                        throw DictationStoreError.peopleMergeUndoOrder
                    }
                    batchRow = try loadMergeBatchHeader(batchID: legBatchID, db: db)
                    effectiveGroupID = legBatchID
                } else {
                    effectiveGroupID = leg.id
                }
                legs = [(leg.id, leg.target, leg.source, leg.sequence)]
            }

            guard !legs.isEmpty, let maxSequence = legs.map(\.sequence).max() else {
                throw DictationStoreError.invalidPeopleMerge
            }
            let targetID = batchRow?.targetID ?? legs[0].target
            let targetMerged = try MeetingChatSQL.rows(
                "SELECT merged_into_id FROM meeting_people WHERE id = ?",
                [.text(targetID)],
                db: db
            ) { sqlite3_column_type($0, 0) != SQLITE_NULL }.first ?? false
            guard !targetMerged else { throw DictationStoreError.peopleMergeUndoOrder }

            let involvedIDs = Array(Set([targetID] + legs.map(\.source)))
            let placeholders = involvedIDs.map { _ in "?" }.joined(separator: ",")
            var overlapValues: [MeetingChatSQL.Value] = [.text(effectiveGroupID), .integer(maxSequence)]
            overlapValues.append(contentsOf: involvedIDs.map { .text($0) })
            overlapValues.append(contentsOf: involvedIDs.map { .text($0) })
            let later = try MeetingChatSQL.rows(
                """
                SELECT 1 FROM meeting_people_merges
                WHERE undone = 0
                  AND COALESCE(batch_id, id) != ?
                  AND rowid > ?
                  AND (target_id IN (\(placeholders)) OR source_id IN (\(placeholders)))
                LIMIT 1
                """,
                overlapValues,
                db: db
            ) { _ in true }.first ?? false
            guard !later else { throw DictationStoreError.peopleMergeUndoOrder }

            for leg in legs {
                try undoSingleMergeLeg(legID: leg.id, target: leg.target, source: leg.source, db: db)
            }

            if let batchRow {
                let mergeAliasSource = "merge:\(batchRow.batchID)"
                try MeetingChatSQL.execute(
                    "DELETE FROM meeting_person_aliases WHERE person_id = ? AND source_identifier = ?",
                    [.text(batchRow.targetID), .text(mergeAliasSource)],
                    db: db
                )
                // Only restore previous display name if the user did not manually edit it after the merge.
                try MeetingChatSQL.execute(
                    """
                    UPDATE meeting_people
                    SET display_name = ?, display_name_is_manual = ?
                    WHERE id = ? AND display_name = ?
                    """,
                    [
                        .text(batchRow.previousName),
                        .integer(Int64(batchRow.previousManual)),
                        .text(batchRow.targetID),
                        .text(batchRow.appliedName)
                    ],
                    db: db
                )
                try MeetingChatSQL.execute(
                    "UPDATE meeting_people_merge_batches SET undone = 1 WHERE batch_id = ?",
                    [.text(batchRow.batchID)],
                    db: db
                )
            }
        }
    }

    private struct MergeBatchHeader {
        let batchID: String
        let targetID: String
        let previousName: String
        let previousManual: Int32
        let appliedName: String
    }

    private func loadMergeBatchHeader(batchID: String, db: OpaquePointer?) throws -> MergeBatchHeader? {
        try MeetingChatSQL.rows(
            """
            SELECT batch_id, target_id, previous_target_name, previous_target_name_is_manual, applied_canonical_name
            FROM meeting_people_merge_batches
            WHERE batch_id = ? AND undone = 0
            """,
            [.text(batchID)],
            db: db
        ) { stmt in
            MergeBatchHeader(
                batchID: MeetingChatSQL.text(stmt, 0),
                targetID: MeetingChatSQL.text(stmt, 1),
                previousName: MeetingChatSQL.text(stmt, 2),
                previousManual: sqlite3_column_int(stmt, 3),
                appliedName: MeetingChatSQL.text(stmt, 4)
            )
        }.first
    }

    private func undoSingleMergeLeg(legID: String, target: String, source: String, db: OpaquePointer?) throws {
        try MeetingChatSQL.execute(
            "UPDATE meeting_people SET merged_into_id = NULL WHERE id = ? AND merged_into_id = ?",
            [.text(source), .text(target)],
            db: db
        )
        try MeetingChatSQL.execute(
            """
            UPDATE meeting_participants SET person_id = ? WHERE person_id = ? AND (
                participant_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id = ?)
                OR EXISTS(SELECT 1 FROM meeting_people_merge_participants x
                          WHERE x.merge_id = ? AND x.meeting_id = meeting_participants.meeting_id
                            AND x.identifier = meeting_participants.participant_identifier)
            )
            """,
            [.text(source), .text(target), .text(legID), .text(legID)],
            db: db
        )
        try MeetingChatSQL.execute(
            "UPDATE meeting_person_identifiers SET person_id = ? WHERE person_id = ? AND identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id = ?)",
            [.text(source), .text(target), .text(legID)],
            db: db
        )
        // Restore emails (explicit column lists preserving label).
        try MeetingChatSQL.execute(
            """
            INSERT OR IGNORE INTO meeting_person_emails(person_id, email, source_identifier, label)
            SELECT ?, e.email, e.source_identifier, e.label
            FROM meeting_people_merge_emails e
            WHERE e.merge_id = ?
              AND EXISTS(SELECT 1 FROM meeting_person_emails t
                         WHERE t.person_id = ? AND t.email = e.email COLLATE NOCASE AND t.source_identifier = e.source_identifier)
            """,
            [.text(source), .text(legID), .text(target)],
            db: db
        )
        try MeetingChatSQL.execute(
            """
            DELETE FROM meeting_person_emails WHERE person_id = ? AND EXISTS(
                SELECT 1 FROM meeting_people_merge_emails e
                WHERE e.merge_id = ? AND e.target_had = 0
                  AND e.email = meeting_person_emails.email COLLATE NOCASE
                  AND e.source_identifier = meeting_person_emails.source_identifier
            )
            """,
            [.text(target), .text(legID)],
            db: db
        )
        // Addresses discovered after the merge under moved source identifiers follow those identifiers back.
        try MeetingChatSQL.execute(
            """
            INSERT OR IGNORE INTO meeting_person_emails(person_id, email, source_identifier, label)
            SELECT ?, t.email, t.source_identifier, t.label
            FROM meeting_person_emails t
            WHERE t.person_id = ?
              AND t.source_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id = ?)
            """,
            [.text(source), .text(target), .text(legID)],
            db: db
        )
        try MeetingChatSQL.execute(
            """
            DELETE FROM meeting_person_emails WHERE person_id = ?
              AND source_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id = ?)
              AND NOT EXISTS (SELECT 1 FROM meeting_people_merge_emails e
                              WHERE e.merge_id = ? AND e.target_had = 1
                                AND e.email = meeting_person_emails.email COLLATE NOCASE
                                AND e.source_identifier = meeting_person_emails.source_identifier)
            """,
            [.text(target), .text(legID), .text(legID)],
            db: db
        )

        try MeetingChatSQL.execute(
            """
            INSERT OR IGNORE INTO meeting_person_phones(person_id, normalized_phone, display_phone, label, source_identifier)
            SELECT ?, p.normalized_phone, p.display_phone, p.label, p.source_identifier
            FROM meeting_people_merge_phones p
            WHERE p.merge_id = ?
              AND EXISTS(SELECT 1 FROM meeting_person_phones t
                         WHERE t.person_id = ? AND t.normalized_phone = p.normalized_phone AND t.source_identifier = p.source_identifier)
            """,
            [.text(source), .text(legID), .text(target)],
            db: db
        )
        try MeetingChatSQL.execute(
            """
            DELETE FROM meeting_person_phones WHERE person_id = ? AND EXISTS(
                SELECT 1 FROM meeting_people_merge_phones p
                WHERE p.merge_id = ? AND p.target_had = 0
                  AND p.normalized_phone = meeting_person_phones.normalized_phone
                  AND p.source_identifier = meeting_person_phones.source_identifier
            )
            """,
            [.text(target), .text(legID)],
            db: db
        )
        try MeetingChatSQL.execute(
            """
            INSERT OR IGNORE INTO meeting_person_phones(person_id, normalized_phone, display_phone, label, source_identifier)
            SELECT ?, t.normalized_phone, t.display_phone, t.label, t.source_identifier
            FROM meeting_person_phones t
            WHERE t.person_id = ?
              AND t.source_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id = ?)
            """,
            [.text(source), .text(target), .text(legID)],
            db: db
        )
        try MeetingChatSQL.execute(
            """
            DELETE FROM meeting_person_phones WHERE person_id = ?
              AND source_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id = ?)
              AND NOT EXISTS (SELECT 1 FROM meeting_people_merge_phones p
                              WHERE p.merge_id = ? AND p.target_had = 1
                                AND p.normalized_phone = meeting_person_phones.normalized_phone
                                AND p.source_identifier = meeting_person_phones.source_identifier)
            """,
            [.text(target), .text(legID), .text(legID)],
            db: db
        )

        try MeetingChatSQL.execute(
            """
            INSERT OR IGNORE INTO meeting_person_aliases(person_id, alias, source_identifier)
            SELECT ?, a.alias, a.source_identifier
            FROM meeting_people_merge_aliases a
            WHERE a.merge_id = ?
              AND EXISTS(SELECT 1 FROM meeting_person_aliases t
                         WHERE t.person_id = ? AND t.alias = a.alias COLLATE NOCASE AND t.source_identifier = a.source_identifier)
            """,
            [.text(source), .text(legID), .text(target)],
            db: db
        )
        try MeetingChatSQL.execute(
            """
            DELETE FROM meeting_person_aliases WHERE person_id = ? AND EXISTS(
                SELECT 1 FROM meeting_people_merge_aliases a
                WHERE a.merge_id = ? AND a.target_had = 0
                  AND a.alias = meeting_person_aliases.alias COLLATE NOCASE
                  AND a.source_identifier = meeting_person_aliases.source_identifier
            )
            """,
            [.text(target), .text(legID)],
            db: db
        )
        // Nicknames imported after the merge under moved source identifiers follow those identifiers back.
        try MeetingChatSQL.execute(
            """
            INSERT OR IGNORE INTO meeting_person_aliases(person_id, alias, source_identifier)
            SELECT ?, t.alias, t.source_identifier
            FROM meeting_person_aliases t
            WHERE t.person_id = ?
              AND t.source_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id = ?)
            """,
            [.text(source), .text(target), .text(legID)],
            db: db
        )
        try MeetingChatSQL.execute(
            """
            DELETE FROM meeting_person_aliases WHERE person_id = ?
              AND source_identifier IN (SELECT identifier FROM meeting_people_merge_identifiers WHERE merge_id = ?)
              AND NOT EXISTS (SELECT 1 FROM meeting_people_merge_aliases a
                              WHERE a.merge_id = ? AND a.target_had = 1
                                AND a.alias = meeting_person_aliases.alias COLLATE NOCASE
                                AND a.source_identifier = meeting_person_aliases.source_identifier)
            """,
            [.text(target), .text(legID), .text(legID)],
            db: db
        )

        // Restore N:1 speaker profile pointers (zero biometric BLOBs stored in journal).
        try MeetingChatSQL.execute(
            """
            UPDATE speaker_profiles SET person_id = ?
            WHERE person_id = ?
              AND id IN (SELECT profile_id FROM meeting_people_merge_speaker_profiles WHERE merge_id = ?)
            """,
            [.text(source), .text(target), .text(legID)],
            db: db
        )

        try MeetingChatSQL.execute("UPDATE meeting_people_merges SET undone = 1 WHERE id = ?", [.text(legID)], db: db)
    }
}
