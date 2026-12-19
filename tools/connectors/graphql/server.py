"""A small GraphQL API with invented store data for Niu's GraphQL connector self-test.

Root lists page the way most public GraphQL APIs do (Relay connections: first/after, last/before, edges, nodes,
pageInfo), with a free-text `query`, a `sortKey` enum and `reverse`; single objects are reached by `node(id:)` or by
a singular root field. Mutations update, create and delete products, and update customers and orders, in memory
(a restart puts the data back). Every request needs the header X-Access-Token: niu-demo-only. Nothing here is real data.
"""
import base64
import json
import random
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from graphql import build_schema, graphql_sync

SDL = """
scalar DateTime
scalar Decimal
scalar URL

interface Node { id: ID! }

type PageInfo { hasNextPage: Boolean! hasPreviousPage: Boolean! startCursor: String endCursor: String }

enum CurrencyCode { EUR USD GBP }
enum ProductStatus { ACTIVE DRAFT ARCHIVED }
enum OrderFinancialStatus { PENDING PAID REFUNDED }
enum ProductSortKeys { ID TITLE CREATED_AT INVENTORY }
enum CustomerSortKeys { ID NAME CREATED_AT }
enum OrderSortKeys { ID CREATED_AT TOTAL }

type Money { amount: Decimal! currencyCode: CurrencyCode! }
type SEO { title: String description: String }

"A product in the catalogue."
type Product implements Node {
  id: ID!
  title: String!
  handle: String!
  "Long text, sometimes several paragraphs."
  description: String!
  status: ProductStatus!
  vendor: String
  tags: [String!]!
  totalInventory: Int!
  giftCard: Boolean!
  price: Money!
  seo: SEO!
  onlineStoreUrl: URL
  createdAt: DateTime!
  updatedAt: DateTime!
  variants(first: Int, after: String, last: Int, before: String): VariantConnection!
}
type ProductEdge { cursor: String! node: Product! }
type ProductConnection { edges: [ProductEdge!]! nodes: [Product!]! pageInfo: PageInfo! }

type Variant implements Node {
  id: ID!
  sku: String
  title: String!
  price: Money!
  inventoryQuantity: Int!
  weight: Float
  product: Product!
}
type VariantEdge { cursor: String! node: Variant! }
type VariantConnection { edges: [VariantEdge!]! nodes: [Variant!]! pageInfo: PageInfo! }

type Customer implements Node {
  id: ID!
  firstName: String
  lastName: String
  email: String
  acceptsMarketing: Boolean!
  note: String
  tags: [String!]!
  createdAt: DateTime!
  orders(first: Int, after: String, last: Int, before: String): OrderConnection!
}
type CustomerEdge { cursor: String! node: Customer! }
type CustomerConnection { edges: [CustomerEdge!]! nodes: [Customer!]! pageInfo: PageInfo! }

type LineItem implements Node { id: ID! title: String! quantity: Int! variant: Variant }
type LineItemEdge { cursor: String! node: LineItem! }
type LineItemConnection { edges: [LineItemEdge!]! nodes: [LineItem!]! pageInfo: PageInfo! }

type Order implements Node {
  id: ID!
  name: String!
  createdAt: DateTime!
  financialStatus: OrderFinancialStatus!
  customer: Customer
  total: Money!
  note: String
  lineItems(first: Int, after: String, last: Int, before: String): LineItemConnection!
}
type OrderEdge { cursor: String! node: Order! }
type OrderConnection { edges: [OrderEdge!]! nodes: [Order!]! pageInfo: PageInfo! }

type Currency { code: CurrencyCode! name: String! symbol: String! }
type Shop { name: String! email: String! currency: CurrencyCode! }

type Query {
  node(id: ID!): Node
  product(id: ID!): Product
  variant(id: ID!): Variant
  customer(id: ID!): Customer
  order(id: ID!): Order
  products(first: Int, after: String, last: Int, before: String, query: String, sortKey: ProductSortKeys, reverse: Boolean): ProductConnection!
  productVariants(first: Int, after: String, last: Int, before: String, query: String): VariantConnection!
  customers(first: Int, after: String, last: Int, before: String, query: String, sortKey: CustomerSortKeys, reverse: Boolean): CustomerConnection!
  orders(first: Int, after: String, last: Int, before: String, query: String, sortKey: OrderSortKeys, reverse: Boolean): OrderConnection!
  currencies: [Currency!]!
  shop: Shop!
}

type UserError { field: [String!] message: String! }
input SEOInput { title: String description: String }
input ProductUpdateInput { id: ID! title: String status: ProductStatus vendor: String tags: [String!] giftCard: Boolean seo: SEOInput }
input ProductCreateInput { title: String! status: ProductStatus vendor: String tags: [String!] seo: SEOInput }
input ProductDeleteInput { id: ID! }
type ProductUpdatePayload { product: Product userErrors: [UserError!]! }
type ProductCreatePayload { product: Product userErrors: [UserError!]! }
type ProductDeletePayload { deletedProductId: ID userErrors: [UserError!]! }
input CustomerInput { firstName: String lastName: String email: String note: String acceptsMarketing: Boolean tags: [String!] }
input OrderInput { id: ID! note: String customerId: ID }
type OrderUpdatePayload { order: Order userErrors: [UserError!]! }

"Three shapes on purpose: the id inside the input (products, orders), or as its own argument with the verb first (customers)."
type Mutation {
  productUpdate(product: ProductUpdateInput!): ProductUpdatePayload!
  productCreate(product: ProductCreateInput!): ProductCreatePayload!
  productDelete(input: ProductDeleteInput!): ProductDeletePayload!
  updateCustomer(id: ID!, input: CustomerInput!): Customer
  orderUpdate(input: OrderInput!): OrderUpdatePayload!
}
"""

TOKEN = "niu-demo-only"
MAX_PAGE = 250
rng = random.Random(7)
base = datetime(2026, 1, 5, 9, 0, tzinfo=timezone.utc)


def gid(kind, n):
    return f"gid://niu-demo/{kind}/{n}"


def stamp(days):
    return (base + timedelta(days=days, minutes=rng.randint(0, 1440))).isoformat().replace("+00:00", "Z")


WORDS = "linen wool cotton oak walnut ceramic brass amber slate moss coral ivory cobalt sage".split()
NAMES = "Aina Bru Clara Dídac Elna Ferran Gal·la Hug Iris Jan Laia Marc Nil Ona Pau Queralt Roc Sira Tià Vinyet".split()
SURNAMES = "Puig Soler Vila Ferrer Serra Roca Pons Font Mas Casas".split()

products, variants, customers, orders, items = [], [], [], [], []
for n in range(1, 121):
    title = f"{rng.choice(WORDS).title()} {rng.choice(WORDS)} {n}"
    p = {"__typename": "Product", "id": gid("Product", n), "title": title,
         "handle": title.lower().replace(" ", "-"),
         "description": "\n\n".join(f"Paragraph {k + 1} about {title}. " * rng.randint(2, 12) for k in range(rng.randint(1, 3))),
         "status": rng.choice(["ACTIVE", "ACTIVE", "DRAFT", "ARCHIVED"]), "vendor": rng.choice(["Niu Demo", None, "Atelier"]),
         "tags": rng.sample(WORDS, rng.randint(0, 3)), "giftCard": n % 17 == 0,
         "price": {"amount": f"{rng.randint(5, 400)}.{rng.randint(0, 99):02}", "currencyCode": "EUR"},
         "seo": {"title": title if n % 3 else None, "description": None},
         "onlineStoreUrl": f"https://example.invalid/products/{n}" if n % 4 else None,
         "createdAt": stamp(n), "updatedAt": stamp(n + 30), "_variants": []}
    for k in range(1, rng.randint(1, 4) + 1):
        v = {"__typename": "Variant", "id": gid("Variant", len(variants) + 1), "sku": f"SKU-{n:03}-{k}" if k % 3 else None,
             "title": rng.choice(["S", "M", "L", "XL", "Default"]), "inventoryQuantity": rng.randint(0, 80),
             "price": {"amount": p["price"]["amount"], "currencyCode": "EUR"}, "weight": round(rng.uniform(0.1, 3), 2),
             "_product": p}
        variants.append(v)
        p["_variants"].append(v)
    p["totalInventory"] = sum(v["inventoryQuantity"] for v in p["_variants"])
    products.append(p)

for n in range(1, 81):
    first, last = rng.choice(NAMES), rng.choice(SURNAMES)
    customers.append({"__typename": "Customer", "id": gid("Customer", n), "firstName": first, "lastName": last,
                      "email": f"{first.lower().replace('·', '')}.{last.lower()}{n}@example.invalid",
                      "acceptsMarketing": n % 3 == 0, "note": None if n % 5 else "Prefers pickup.",
                      "tags": rng.sample(["vip", "wholesale", "newsletter"], rng.randint(0, 2)), "createdAt": stamp(-n),
                      "_orders": []})

for n in range(1, 501):
    c = rng.choice(customers) if n % 9 else None
    o = {"__typename": "Order", "id": gid("Order", n), "name": f"#{1000 + n}", "createdAt": stamp(n // 3),
         "financialStatus": rng.choice(["PAID", "PAID", "PENDING", "REFUNDED"]), "_customer": c,
         "note": None if n % 7 else "Gift wrap, please.", "_items": []}
    total = 0.0
    for k in range(rng.randint(1, 4)):
        v = rng.choice(variants)
        q = rng.randint(1, 3)
        total += q * float(v["price"]["amount"])
        li = {"__typename": "LineItem", "id": gid("LineItem", len(items) + 1), "title": v["_product"]["title"],
              "quantity": q, "variant": v}
        items.append(li)
        o["_items"].append(li)
    o["total"] = {"amount": f"{total:.2f}", "currencyCode": "EUR"}
    orders.append(o)
    if c:
        c["_orders"].append(o)

by_id = {x["id"]: x for x in products + variants + customers + orders + items}


def cursor(i):
    return base64.b64encode(f"i:{i}".encode()).decode()


def index(c):
    try:
        return int(base64.b64decode(c).decode().split(":")[1])
    except Exception as e:
        raise ValueError(f"Invalid cursor: {c}") from e


def connection(rows, first=None, after=None, last=None, before=None):
    for n in (first, last):
        if n is not None and not 0 <= n <= MAX_PAGE:
            raise ValueError(f"first and last must be between 0 and {MAX_PAGE}")
    if first is None and last is None:
        raise ValueError("You must provide one of first or last")
    start, end = 0, len(rows)
    if after:
        start = index(after) + 1
    if before:
        end = min(end, index(before))
    window = list(range(start, end))
    if first is not None:
        window = window[:first]
    if last is not None:
        window = window[-last:] if last else []
    edges = [{"cursor": cursor(i), "node": rows[i]} for i in window]
    return {"edges": edges, "nodes": [e["node"] for e in edges],
            "pageInfo": {"hasNextPage": bool(window) and window[-1] < end - 1,
                         "hasPreviousPage": bool(window) and window[0] > start,
                         "startCursor": edges[0]["cursor"] if edges else None,
                         "endCursor": edges[-1]["cursor"] if edges else None}}


def camel(name):
    head, *rest = name.split("_")
    return head + "".join(w.title() for w in rest)


def field_value(row, path):
    v = row
    for part in path.split("."):
        key = camel(part)
        v = v.get(key, v.get("_" + key)) if isinstance(v, dict) else None
    return v


def matches(row, term, fields):
    neg = term.startswith("-")
    term = term[1:] if neg else term
    key, sep, value = term.partition(":")
    if not sep:
        key, value = "", term
    op = ""
    for o in ("<=", ">=", "<", ">"):
        if value.startswith(o):
            op, value = o, value[len(o):]
            break
    value = value.strip('"')
    if not key:
        hit = any(value.lower() in str(row.get(k, "") or "").lower() for k in fields)
    else:
        v = field_value(row, key)
        text = "" if v is None else (v if isinstance(v, str) else json.dumps(v))
        if value == "*":
            hit = v is not None and v != ""
        elif value.endswith("*"):
            hit = text.lower().startswith(value[:-1].lower())
        elif op:
            a, b = text, value
            try:
                a, b = float(a), float(b)
            except ValueError:
                pass
            hit = {"<": a < b, ">": a > b, "<=": a <= b, ">=": a >= b}[op] if text else False
        else:
            hit = text.lower() == value.lower()
    return hit != neg


def search(rows, query, fields):
    """Terms ANDed (OR between terms where written): `word`, `field:value`, `-field:value`, `field:>v`, `field:v*`,
    `field:*`; fields in snake case, `customer.id` follows a relation."""
    if not query:
        return rows
    import shlex
    terms = shlex.split(query.replace("(", " ").replace(")", " "), posix=False)
    groups, current = [], []
    for t in terms:
        if t == "OR":
            continue
        current.append(t)
    # OR: any term of the query matches (only used with a single OR-joined group by Niu's tests).
    if " OR " in query:
        return [r for r in rows if any(matches(r, t, fields) for t in current)]
    return [r for r in rows if all(matches(r, t, fields) for t in current)]


SORTS = {"ID": lambda r: int(r["id"].rsplit("/", 1)[1]), "TITLE": lambda r: r["title"].lower(),
         "CREATED_AT": lambda r: r["createdAt"], "INVENTORY": lambda r: r["totalInventory"],
         "NAME": lambda r: ((r["lastName"] or "") + (r["firstName"] or "")).lower(),
         "TOTAL": lambda r: float(r["total"]["amount"])}


def root_list(rows, fields):
    def resolve(_info, query=None, sortKey=None, reverse=False, **page):
        found = search(rows, query, fields)
        found = sorted(found, key=SORTS[sortKey or "ID"], reverse=bool(reverse))
        return connection(found, **page)
    return resolve


def single(_info, id):
    return by_id.get(id)


ROOT = {
    "node": single, "product": single, "variant": single, "customer": single, "order": single,
    "products": root_list(products, ["title", "handle", "vendor", "description"]),
    "productVariants": root_list(variants, ["sku", "title"]),
    "customers": root_list(customers, ["firstName", "lastName", "email"]),
    "orders": root_list(orders, ["name", "note"]),
    "currencies": [{"code": "EUR", "name": "Euro", "symbol": "€"}, {"code": "USD", "name": "US dollar", "symbol": "$"},
                   {"code": "GBP", "name": "Pound sterling", "symbol": "£"}],
    "shop": {"name": "Niu demo store", "email": "shop@example.invalid", "currency": "EUR"},
}

def blank_title(values):
    return "title" in values and not (values["title"] or "").strip()


def product_update(_info, product):
    p = by_id.get(product["id"])
    if not p or p.get("__typename") != "Product":
        return {"product": None, "userErrors": [{"field": ["id"], "message": "Product does not exist"}]}
    if blank_title(product):
        return {"product": None, "userErrors": [{"field": ["title"], "message": "Title can't be blank"}]}
    for k, v in product.items():
        if k == "seo":
            p["seo"] = {**p["seo"], **(v or {})}
        elif k != "id":
            p[k] = v
    p["updatedAt"] = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    return {"product": p, "userErrors": []}


def product_create(_info, product):
    if blank_title(product):
        return {"product": None, "userErrors": [{"field": ["title"], "message": "Title can't be blank"}]}
    n = max(int(p["id"].rsplit("/", 1)[1]) for p in products) + 1
    now = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    p = {"__typename": "Product", "id": gid("Product", n), "title": product["title"],
         "handle": product["title"].lower().replace(" ", "-"), "description": "", "status": product.get("status") or "DRAFT",
         "vendor": product.get("vendor"), "tags": product.get("tags") or [], "giftCard": False, "totalInventory": 0,
         "price": {"amount": "0.00", "currencyCode": "EUR"}, "seo": {"title": None, "description": None, **(product.get("seo") or {})},
         "onlineStoreUrl": None, "createdAt": now, "updatedAt": now, "_variants": []}
    products.append(p)
    by_id[p["id"]] = p
    return {"product": p, "userErrors": []}


def product_delete(_info, input):
    p = by_id.get(input["id"])
    if not p or p.get("__typename") != "Product":
        return {"deletedProductId": None, "userErrors": [{"field": ["id"], "message": "Product does not exist"}]}
    products.remove(p)
    del by_id[p["id"]]
    return {"deletedProductId": p["id"], "userErrors": []}


def update_customer(_info, id, input):
    c = by_id.get(id)
    if not c or c.get("__typename") != "Customer":
        raise ValueError("Customer does not exist")
    c.update(input)
    return c


def order_update(_info, input):
    o = by_id.get(input["id"])
    if not o or o.get("__typename") != "Order":
        return {"order": None, "userErrors": [{"field": ["id"], "message": "Order does not exist"}]}
    if "customerId" in input:
        c = by_id.get(input["customerId"]) if input["customerId"] else None
        if input["customerId"] and (not c or c.get("__typename") != "Customer"):
            return {"order": None, "userErrors": [{"field": ["customerId"], "message": "Customer does not exist"}]}
        if o["_customer"]:
            o["_customer"]["_orders"].remove(o)
        o["_customer"] = c
        if c:
            c["_orders"].append(o)
    if "note" in input:
        o["note"] = input["note"]
    return {"order": o, "userErrors": []}


ROOT.update({"productUpdate": product_update, "productCreate": product_create, "productDelete": product_delete,
             "updateCustomer": update_customer, "orderUpdate": order_update})

LINKS = {"variants": "_variants", "orders": "_orders", "lineItems": "_items"}
schema = build_schema(SDL)


def resolver(source, info, **args):
    """Mapping sources. `_key` entries hold related objects; nested connections page their `_key` list."""
    name = info.field_name
    if not isinstance(source, dict):
        return None
    if name in LINKS and LINKS[name] in source:
        return connection(source[LINKS[name]], **args)
    if "_" + name in source:
        return source["_" + name]
    value = source.get(name)
    return value(info, **args) if callable(value) else value


def type_resolver(value, _info, _type):
    return value.get("__typename")


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path.rstrip("/") != "/graphql":
            return self.reply(404, {"errors": [{"message": "Not found"}]})
        if self.headers.get("X-Access-Token") != TOKEN:
            return self.reply(401, {"errors": [{"message": "Invalid or missing access token"}]})
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        except ValueError:
            return self.reply(400, {"errors": [{"message": "Invalid JSON"}]})
        result = graphql_sync(schema, body.get("query", ""), root_value=ROOT, variable_values=body.get("variables"),
                              operation_name=body.get("operationName"), field_resolver=resolver,
                              type_resolver=type_resolver)
        out = {}
        if result.errors:
            out["errors"] = [e.formatted for e in result.errors]
        if result.data is not None or not result.errors:
            out["data"] = result.data
        self.reply(200, out)

    def reply(self, status, payload):
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
