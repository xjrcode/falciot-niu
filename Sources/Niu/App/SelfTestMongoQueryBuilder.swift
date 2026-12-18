import Foundation

/// The MongoDB query builder as data (`MongoQueryBuilder`): the fields found in documents, how a typed value is read
/// by the field's type, and the find, projection and sort it writes. No server.
enum SelfTestMongoQueryBuilder {
    static func run(_ check: (Bool, String) -> Void) {
        // Filter by This Value adds its condition to the filter already there.
        let add = MongoCollectionModel.addingCondition
        check(add("{}", "a.b", .string("x")) == "{ 'a.b': 'x' }" && add("", "n", .int32(1)) == "{ 'n': 1 }",
              "mongo filter by value: an empty filter gets the condition alone (\(add("{}", "a.b", .string("x"))))")
        check(add("{ 'data.status': 'IMPORTED' }", "data.queue", .string("q")) == "{ 'data.status': 'IMPORTED', 'data.queue': 'q' }",
              "mongo filter by value: added to the filter already there (\(add("{ 'data.status': 'IMPORTED' }", "data.queue", .string("q"))))")
        check(add("{ a: 1, }", "b", .int32(2)) == "{ a: 1, 'b': 2 }", "mongo filter by value: a trailing comma isn't doubled")
        check(add("{\n  a: 1\n}", "b", .int32(2)) == "{\n  a: 1,\n  'b': 2\n}",
              "mongo filter by value: a filter on several lines gets a line of its own (\(add("{\n  a: 1\n}", "b", .int32(2)).debugDescription))")
        check(add("{ a: 1, b: 2 }", "a", .int32(5)) == "{ a: 5, b: 2 }" && add("{ a: 1 }", "a", .int32(1)) == "{ a: 1 }",
              "mongo filter by value: a field already there takes the new value (\(add("{ a: 1, b: 2 }", "a", .int32(5))))")
        check(add("{ a: ", "b", .int32(2)) == "{ 'b': 2 }", "mongo filter by value: a filter that doesn't parse is replaced")
        typealias B = MongoQueryBuilder
        let oid = (try? MongoJSON.parse("ObjectId('65a1b2c3d4e5f60718293a4b')")) ?? .null
        let date = (try? MongoJSON.parse("ISODate('2026-05-02T10:00:00Z')")) ?? .null
        let docs = [
            BSONDocument([("_id", oid), ("status", .string("paid")), ("total", .double(84.5)), ("note", .null),
                          ("customer", .document(BSONDocument([("name", .string("Anna")), ("city", .string("Lleida"))]))),
                          ("lines", .array([.int32(1)])), ("at", date)]),
            BSONDocument([("_id", oid), ("status", .string("sent")), ("note", .string("gift")), ("zip", .string("25001"))]),
        ]
        let fields = B.fields(docs)
        let samples = Dictionary(fields.map { ($0.path, $0.sample) }, uniquingKeysWith: { a, _ in a })
        check(fields.map(\.path) == ["_id", "status", "total", "note", "customer", "customer.name", "customer.city", "lines", "at", "zip"]
              && samples["note"] == .string("gift"),
              "query builder: fields are the dotted paths in the order first seen, objects opened and arrays not, each with its first value that is not null (\(fields.map(\.path)))")

        func find(_ cs: [B.Condition], any: Bool = false) -> String {
            B.texts(B.State(conditions: cs, any: any), samples: samples).filter
        }
        func c(_ f: String, _ op: B.Op, _ v: String = "") -> B.Condition { B.Condition(field: f, op: op, value: v) }
        let typed = [find([c("status", .eq, "paid")]), find([c("zip", .eq, "25001")]), find([c("total", .gt, "50")]),
                     find([c("_id", .eq, "65a1b2c3d4e5f60718293a4b")]), find([c("at", .gte, "2026-05-01")]), find([c("unknown", .eq, "true")]),
                     find([c("unknown", .eq, "some text")])]
        check(typed[0] == "{ status: 'paid' }" && typed[1] == "{ zip: '25001' }" && typed[2] == "{ total: { $gt: 50 } }"
              && typed[3].contains("ObjectId('65a1b2c3d4e5f60718293a4b')") && typed[4].contains("ISODate(") && typed[5] == "{ unknown: true }"
              && typed[6] == "{ unknown: 'some text' }",
              "query builder: a value is read by the field's type (text, number, ObjectId, date), shell syntax for an unknown field, else text (\(typed))")

        let ops = [find([c("status", .ne, "paid")]), find([c("status", .inList, "paid, sent")]), find([c("note", .exists)]),
                   find([c("note", .missing)]), find([c("note", .isNull)]), find([c("customer.name", .contains, "a.b")]),
                   find([c("customer.name", .startsWith, "An")])]
        check(ops[0] == "{ status: { $ne: 'paid' } }" && ops[1] == "{ status: { $in: [ 'paid', 'sent' ] } }" && ops[2] == "{ note: { $exists: true } }"
              && ops[3] == "{ note: { $exists: false } }" && ops[4] == "{ note: null }" && ops[5].contains("a\\.b") && ops[6].contains("^An"),
              "query builder: each operator writes its own match, text searches escaped and case-insensitive (\(ops))")

        let many = [find([c("status", .eq, "paid"), c("total", .gt, "50")]), find([c("total", .gte, "10"), c("total", .lt, "20")]),
                    find([c("status", .eq, "paid"), c("status", .eq, "sent")], any: true), find([c("", .eq, "x")]),
                    find([c("status", .eq, "paid"), c("", .eq, "x")], any: true)]
        check(many[0] == "{ status: 'paid', total: { $gt: 50 } }" && many[1] == "{ $and: [ { total: { $gte: 10 } }, { total: { $lt: 20 } } ] }"
              && many[2] == "{ $or: [ { status: 'paid' }, { status: 'sent' } ] }" && many[3] == "{}" && many[4] == "{ status: 'paid' }",
              "query builder: all conditions in one document, $and when a field repeats, $or for any; one without a field is left out (\(many))")

        var s = B.State()
        s.projected = ["status", "customer.name"]; s.hideID = true
        s.sort = [B.SortKey(field: "at", ascending: false), B.SortKey(field: "status"), B.SortKey(field: "at"), B.SortKey(field: " ")]
        let t = B.texts(s, samples: samples), none = B.texts(B.State(), samples: samples)
        check(t.projection == "{ status: 1, 'customer.name': 1, _id: 0 }" && t.sort == "{ at: -1, status: 1 }"
              && none.filter == "{}" && none.projection.isEmpty && none.sort.isEmpty
              && (try? MongoJSON.parseDocument(t.projection)) != nil && (try? MongoJSON.parseDocument(many[1])) != nil,
              "query builder: the projection names the fields (and hides _id), the sort keeps each field once in order, nothing chosen writes nothing, and what it writes parses back (\(t.projection) · \(t.sort))")
    }
}
