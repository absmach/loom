import unittest

from service.health import status_reply
from service.router import route


class RouterTests(unittest.TestCase):
    def test_existing_status_contract(self):
        for state in ("ready", "degraded"):
            self.assertEqual(route("/status", state), status_reply(state))

    def test_unknown_route(self):
        self.assertEqual(route("/missing"), (404, b"not found\n"))


if __name__ == "__main__":
    unittest.main()
