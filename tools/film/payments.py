"""The payments API of the film: the GraphQL test server of tools/connectors, with ten invented invoices for orders.

Listens on 127.0.0.1:38192 only. INV-1006 is paid and INV-1004 is pending, as the film's captions say.
"""
import sys
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "connectors" / "graphql"))
import server  # noqa: E402

TOTALS = [47.90, 95.50, 19, 29, 89.50, 154.90, 9.90, 48.90, 59, 24.90]
PENDING, REFUNDED = {3, 4, 8}, {5, 10}

del server.orders[len(TOTALS):]   # in place: the server's resolvers hold this same list
for n, (order, total) in enumerate(zip(server.orders, TOTALS), 1):
    order.update(name=f"INV-{1000 + n}", createdAt=f"2026-05-{n + 1:02d}T12:00:00Z", note=None, _customer=None,
                 financialStatus="PENDING" if n in PENDING else "REFUNDED" if n in REFUNDED else "PAID",
                 total={"amount": str(total), "currencyCode": "EUR"})

if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", 38192), server.Handler).serve_forever()
