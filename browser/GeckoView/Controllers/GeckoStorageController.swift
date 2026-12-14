//
//  GeckoStorageController.swift
//  Reynard
//
//  Created by Minh Ton on 23/6/26.
//

import Foundation

public enum GeckoStorageClearFlags {
    public static let cookies: Int64 = 1 << 0
    public static let networkCache: Int64 = 1 << 1
    public static let imageCache: Int64 = 1 << 2
    public static let history: Int64 = 1 << 3
    public static let domStorages: Int64 = 1 << 4
    public static let authSessions: Int64 = 1 << 5
    public static let allCaches: Int64 = networkCache | imageCache
}

public enum GeckoStorageController {
    public static func clearData(flags: Int64) async throws {
        _ = try await GeckoEventDispatcherWrapper.runtimeInstance.query(
            type: "GeckoView:ClearData",
            message: ["flags": flags]
        )
    }
    
    public static func clearData(forHost host: String, flags: Int64) async throws {
        _ = try await GeckoEventDispatcherWrapper.runtimeInstance.query(
            type: "GeckoView:ClearHostData",
            message: [
                "host": host,
                "flags": flags,
            ]
        )
    }
    
    public static func clearHistory(since startDate: Date?) async throws {
        if let startDate {
            _ = try await GeckoEventDispatcherWrapper.runtimeInstance.query(
                type: "GeckoView:ClearData",
                message: [
                    "flags": GeckoStorageClearFlags.history,
                    "from": prTime(from: startDate),
                    "to": prTime(from: Date()),
                ]
            )
            return
        }
        
        try await clearData(flags: GeckoStorageClearFlags.history)
    }
    
    public static func clearTranslationModelCache() async {
        _ = try? await GeckoEventDispatcherWrapper.runtimeInstance.query(
            type: "GeckoView:Translations:ManageModel",
            message: [
                "operation": "delete",
                "operationLevel": "cache",
            ]
        )
    }
    
    /// Clears cookies, site data and QuotaManager storage for one GeckoView session context
    /// (`gvctx...`). GeckoViewStorageController handles `GeckoView:ClearSessionContextData`
    /// without invoking a query callback, so this must be dispatched one-way.
    public static func clearSessionContextData(contextId: String) {
        precondition(
            GeckoSessionSettings.isValidSessionContextId(contextId),
            "contextId must match ^gvctx(-)?([a-f0-9]+)$"
        )
        GeckoEventDispatcherWrapper.runtimeInstance.dispatch(
            type: "GeckoView:ClearSessionContextData",
            message: ["contextId": contextId]
        )
    }
    
    private static func prTime(from date: Date) -> Int64 {
        return Int64(date.timeIntervalSince1970 * 1_000_000)
    }
}
