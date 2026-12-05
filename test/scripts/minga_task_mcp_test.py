import json
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import unittest


CLIENT = Path(__file__).resolve().parents[2] / "scripts" / "minga-task-mcp"


class TaskMCPTransportTest(unittest.TestCase):
    def test_a_lost_reply_requires_explicit_reconciliation_with_the_same_uuid(self):
        with tempfile.TemporaryDirectory(prefix="minga-task-", dir="/tmp") as tmp:
            runtime = Path(tmp).resolve()
            generation = "a" * 22
            socket_path = runtime / (generation + ".sock")
            descriptor = runtime / (generation + ".json")
            checkout = runtime / "checkout"
            checkout.mkdir()
            descriptor.write_text(json.dumps({
                "checkout": str(checkout), "generation": generation, "token": "b" * 43,
                "socket": str(socket_path), "version": 1,
            }))
            descriptor.chmod(0o600)

            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                listener.bind(str(socket_path))
                socket_path.chmod(0o600)
                listener.listen(1)
                listener.settimeout(3)

                with subprocess.Popen([str(CLIENT), "--checkout", str(checkout),
                                       "--descriptor", str(descriptor)],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      text=True) as cli:
                    try:
                        args = {"goal": "Read only note.txt", "submission_id":
                                "78619e67-9523-4eb4-a241-4df41af0b954"}
                        self.send_submit(cli, 1, args)
                        self.assertEqual(self.receive_submit(listener), args)
                        lost_reply = json.loads(cli.stdout.readline())["result"]
                        self.assertTrue(lost_reply["isError"])
                        self.assertEqual(lost_reply["content"][0]["text"], "submission_unknown")
                        self.assertIn("same UUID and goal", lost_reply["content"][1]["text"])

                        self.send_submit(cli, 2, args)
                        receipt = {"handle": "c" * 32, "state": "working"}
                        self.assertEqual(self.receive_submit(listener, {"result": receipt}), args)
                        reconciled = json.loads(cli.stdout.readline())["result"]
                        self.assertEqual(reconciled["structuredContent"], receipt)

                        socket_path.unlink()
                        self.send_submit(cli, 3, args)
                        refused = json.loads(cli.stdout.readline())["result"]
                        self.assertEqual(refused["content"][0]["text"], "editor_unavailable")
                    finally:
                        cli.stdin.close()
                        cli.wait(timeout=3)

    def send_submit(self, cli, message_id, args):
        cli.stdin.write(json.dumps({
            "jsonrpc": "2.0", "id": message_id, "method": "tools/call",
            "params": {"name": "submit_task", "arguments": args},
        }) + "\n")
        cli.stdin.flush()

    def receive_submit(self, listener, reply=None):
        connection, _ = listener.accept()
        with connection, connection.makefile("rb") as stream:
            connection.settimeout(3)
            size, = struct.unpack("!I", stream.read(4))
            request = json.loads(stream.read(size))
            self.assertEqual(request["op"], "submit_task")
            if reply is not None:
                payload = json.dumps(reply).encode()
                connection.sendall(struct.pack("!I", len(payload)) + payload)
            return {key: request[key] for key in ("goal", "submission_id")}


if __name__ == "__main__":
    unittest.main()
