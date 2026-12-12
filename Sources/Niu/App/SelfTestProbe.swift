import Foundation

/// The read-only probe run (`--perf-probe`, `ReadOnlyRun`), offline: what it would let through and refuse, without
/// being one (in this run nothing is blocked or refused).
enum SelfTestProbe {
    static func run(_ check: (Bool, String) -> Void) {
        check(!ReadOnlyRun.active && !ReadOnlyRun.blocksWrite("self-test") && ReadOnlyRun.blocked.isEmpty,
              "probe: an ordinary run is not a probe run and blocks no write")

        let sqlReads = ["SELECT * FROM t LIMIT 300", "SET search_path TO public", "USE shop", "SHOW TABLES", "  select count(*) from t"]
        let sqlWrites = ["UPDATE t SET a = 1": "UPDATE", "DELETE FROM t": "DELETE", "INSERT INTO t VALUES (1)": "INSERT",
                         "DROP TABLE t": "DROP", "TRUNCATE t": "TRUNCATE", "CREATE TABLE x (a int)": "CREATE", "ALTER TABLE t ADD b int": "ALTER"]
        check(sqlReads.allSatisfy { ReadOnlyRun.refusal(sql: $0, dialect: .postgres) == nil }
              && sqlWrites.allSatisfy { ReadOnlyRun.refusal(sql: $0.key, dialect: .postgres) == $0.value },
              "probe: SQL that reads (and session settings) goes through; writes and DDL are refused by their first word")

        check(["find", "aggregate", "getMore", "listCollections", "collStats", "hello"].allSatisfy { ReadOnlyRun.refusal(mongo: $0, pipelineWrites: false) == nil }
              && ["insert", "update", "delete", "drop", "createIndexes", "findAndModify", "renameCollection"].allSatisfy { ReadOnlyRun.refusal(mongo: $0, pipelineWrites: false) == $0 }
              && ReadOnlyRun.refusal(mongo: "aggregate", pipelineWrites: true) != nil,
              "probe: MongoDB commands that read go through; writes, and a pipeline with $out or $merge, are refused")

        func redis(_ words: String...) -> [Data] { words.map { Data($0.utf8) } }
        let redisReads = [redis("SCAN", "0", "COUNT", "100"), redis("TYPE", "k"), redis("memory", "usage", "k"), redis("CONFIG", "GET", "maxmemory"),
                          redis("HGETALL", "h"), redis("XRANGE", "s", "-", "+")]
        let redisRefused = [redis("KEYS", "*"), redis("SET", "k", "v"), redis("DEL", "k"), redis("BLPOP", "q", "0"), redis("FLUSHALL"),
                            redis("MEMORY", "PURGE"), redis("CONFIG", "SET", "x", "y"), redis("EVAL", "return 1", "0")]
        check(redisReads.allSatisfy { ReadOnlyRun.refusal(redis: $0) == nil } && redisRefused.allSatisfy { ReadOnlyRun.refusal(redis: $0) != nil },
              "probe: Redis reads go through; KEYS, writes, blocking pops, scripts and subcommands that change something are refused")
    }
}
