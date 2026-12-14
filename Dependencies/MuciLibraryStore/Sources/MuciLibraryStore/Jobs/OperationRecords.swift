//
//  OperationRecords.swift
//  MuciLibraryStore
//
//  Work someone asked for and can look up later (`jobs.*`, §18): kept in
//  `background_job` with kind `automation.*`. The queue never picks these
//  up; whoever runs the work writes its state here.
//

import Foundation
import GRDB

public struct OperationRecord: Sendable, Equatable {
    public enum State: String, Sendable { case queued, running, succeeded, failed, partial, cancelled }

    public var id: String
    /// Without the `automation.` prefix.
    public var kind: String
    public var state: State
    public var createdAt: Int64
    /// The App's own description of the job.
    public var document: String

    public init(id: String, kind: String, state: State, createdAt: Int64, document: String) {
        self.id = id
        self.kind = kind
        self.state = state
        self.createdAt = createdAt
        self.document = document
    }
}

extension LibraryStore {
    static let operationPrefix = "automation."

    public func saveOperations(_ records: [OperationRecord], now: Int64 = LibraryStore.nowMs()) throws {
        guard !records.isEmpty else { return }
        try pool.write { db in
            for record in records {
                try db.execute(sql: """
                    INSERT INTO background_job (id, kind, state, payload, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET state = excluded.state, payload = excluded.payload, updated_at = excluded.updated_at
                    """, arguments: [record.id, Self.operationPrefix + record.kind, record.state.rawValue, record.document, record.createdAt, now])
            }
        }
    }

    /// Newest first: everything unfinished, and the last `limit` others.
    public func operations(limit: Int = 100) throws -> [OperationRecord] {
        try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM background_job WHERE kind GLOB 'automation.*' AND (state IN ('queued', 'running') OR id IN (
                  SELECT id FROM background_job WHERE kind GLOB 'automation.*' AND state NOT IN ('queued', 'running')
                  ORDER BY created_at DESC, rowid DESC LIMIT ?))
                ORDER BY created_at DESC, rowid DESC
                """, arguments: [limit]).compactMap { row in
                guard let state = OperationRecord.State(rawValue: row["state"]), let document: String = row["payload"] else { return nil }
                return OperationRecord(id: row["id"], kind: String((row["kind"] as String).dropFirst(Self.operationPrefix.count)), state: state,
                                       createdAt: row["created_at"], document: document)
            }
        }
    }
}
