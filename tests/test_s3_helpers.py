#!/usr/bin/env python3
"""Unit tests for the stdlib S3 SigV4 and backup helper modules under scripts/subs/backup/.

Usage:
    python3 -B -m unittest discover -s tests -p "test_*.py" -v
"""

from datetime import datetime, timezone
import hashlib
import io
from pathlib import Path
import sys
import unittest
from unittest import mock
from urllib import error as urllib_error

REPO_ROOT = Path(__file__).resolve().parent.parent
S3_HELPERS_DIR = REPO_ROOT / "scripts" / "subs" / "backup"
if str(S3_HELPERS_DIR) not in sys.path:
    sys.path.insert(0, str(S3_HELPERS_DIR))

import s3_ensure_bucket  # noqa: E402
import s3_list_backups  # noqa: E402
import s3_sigv4_request  # noqa: E402
from s3_url_style import UrlStyle  # noqa: E402


class _FakeHttpResponse:
    """Minimal context-manager mock for urllib.request.urlopen responses."""

    def __init__(self, status: int, body: bytes) -> None:
        self.status = status
        self._body = body

    def read(self) -> bytes:
        return self._body

    def __enter__(self) -> "_FakeHttpResponse":
        return self

    def __exit__(self, exc_type, exc_val, exc_tb) -> bool:
        return False


class TestUrlStyle(unittest.TestCase):
    """Tests the closed UrlStyle enum variants."""

    def test_enum_variants(self) -> None:
        self.assertEqual(UrlStyle.PATH.value, "path")
        self.assertEqual(UrlStyle.VIRTUAL.value, "virtual")
        self.assertEqual([style.value for style in UrlStyle], ["path", "virtual"])


class TestS3SigV4Request(unittest.TestCase):
    """Tests URL construction, canonical query encoding, and SigV4 request signing."""

    def test_build_target_parts_styles_and_ports(self) -> None:
        cases = [
            (
                "http://127.0.0.1:9100",
                "clickhouse-backups",
                "",
                UrlStyle.PATH,
                ("http", "127.0.0.1:9100", "/clickhouse-backups"),
            ),
            (
                "http://127.0.0.1:80/",
                "my-bucket",
                "/backups/snap 1/meta.xml",
                UrlStyle.PATH,
                ("http", "127.0.0.1", "/my-bucket/backups/snap%201/meta.xml"),
            ),
            (
                "https://s3.ap-southeast-1.amazonaws.com:443",
                "my-bucket",
                "backups/snap-1",
                UrlStyle.VIRTUAL,
                ("https", "my-bucket.s3.ap-southeast-1.amazonaws.com", "/backups/snap-1"),
            ),
            (
                "https://s3.example.com:8443",
                "my-bucket",
                "",
                UrlStyle.VIRTUAL,
                ("https", "my-bucket.s3.example.com:8443", "/"),
            ),
        ]
        for endpoint, bucket, key, style, expected in cases:
            with self.subTest(endpoint=endpoint, key=key, style=style):
                actual = s3_sigv4_request._build_target_parts(endpoint, bucket, key, style)
                self.assertEqual(actual, expected)

    def test_build_target_parts_rejects_invalid_endpoint(self) -> None:
        for bad_endpoint in ("ftp://s3.example.com", "s3.example.com", "http://"):
            with self.subTest(endpoint=bad_endpoint):
                with self.assertRaises(ValueError):
                    s3_sigv4_request._build_target_parts(bad_endpoint, "bucket", "", UrlStyle.PATH)

    def test_build_canonical_query_sorts_and_encodes(self) -> None:
        query = s3_sigv4_request._build_canonical_query(
            {
                "prefix": "backups/prod/",
                "list-type": "2",
                "continuation-token": "a+b/c=1",
            }
        )
        self.assertEqual(
            query,
            "continuation-token=a%2Bb%2Fc%3D1&list-type=2&prefix=backups%2Fprod%2F",
        )

    def test_send_s3_request_signs_headers_and_handles_http_error(self) -> None:
        fixed_now = datetime(2026, 12, 28, 12, 0, 0, tzinfo=timezone.utc)
        captured_requests = []

        def fake_urlopen(req, timeout=30):
            captured_requests.append((req, timeout))
            if req.get_method() == "PUT":
                return _FakeHttpResponse(200, b"ok")
            raise urllib_error.HTTPError(
                req.full_url,
                404,
                "Not Found",
                {},
                io.BytesIO(b"<Error><Code>NoSuchBucket</Code></Error>"),
            )

        payload = b"<xml>test</xml>"
        with mock.patch("s3_sigv4_request.datetime") as mock_dt, mock.patch(
            "s3_sigv4_request.request.urlopen", side_effect=fake_urlopen
        ):
            mock_dt.now.return_value = fixed_now
            status_put, body_put = s3_sigv4_request.send_s3_request(
                method="PUT",
                endpoint="http://127.0.0.1:9100",
                bucket="ch-backups",
                object_key="",
                query_params={},
                region="us-east-1",
                access_key="ak_test",
                secret_key="sk_test",
                url_style=UrlStyle.PATH,
                payload=payload,
                timeout_seconds=15,
            )
            status_head, body_head = s3_sigv4_request.send_s3_request(
                method="HEAD",
                endpoint="http://127.0.0.1:9100",
                bucket="ch-backups",
                object_key="",
                query_params={},
                region="us-east-1",
                access_key="ak_test",
                secret_key="sk_test",
                url_style=UrlStyle.PATH,
            )

        self.assertEqual((status_put, body_put), (200, b"ok"))
        self.assertEqual((status_head, body_head), (404, b"<Error><Code>NoSuchBucket</Code></Error>"))

        put_req, put_timeout = captured_requests[0]
        self.assertEqual(put_timeout, 15)
        self.assertEqual(put_req.data, payload)
        self.assertEqual(put_req.full_url, "http://127.0.0.1:9100/ch-backups")
        self.assertEqual(put_req.headers["X-amz-date"], "20261228T120000Z")
        self.assertEqual(
            put_req.headers["X-amz-content-sha256"],
            hashlib.sha256(payload).hexdigest(),
        )
        auth_header = put_req.headers["Authorization"]
        self.assertIn("AWS4-HMAC-SHA256 Credential=ak_test/20261228/us-east-1/s3/aws4_request", auth_header)
        self.assertIn("SignedHeaders=host;x-amz-content-sha256;x-amz-date", auth_header)

        head_req, _ = captured_requests[1]
        self.assertIsNone(head_req.data)


class TestS3EnsureBucket(unittest.TestCase):
    """Tests bucket existence checks and conditional creation."""

    def test_ensure_bucket_existing(self) -> None:
        with mock.patch("s3_ensure_bucket.send_s3_request", return_value=(200, b"")) as mock_send:
            result = s3_ensure_bucket.ensure_bucket(
                endpoint="http://127.0.0.1:9100",
                bucket="clickhouse-backups",
                region="us-east-1",
                access_key="ak",
                secret_key="sk",
                url_style=UrlStyle.PATH,
            )
        self.assertEqual(result, "exists")
        self.assertEqual(mock_send.call_count, 1)
        self.assertEqual(mock_send.call_args.kwargs["method"], "HEAD")

    def test_ensure_bucket_creates_with_and_without_location_constraint(self) -> None:
        cases = [
            ("us-east-1", 204, b"", "created"),
            ("ap-southeast-1", 200, b"LocationConstraint>ap-southeast-1<", "created"),
            ("us-east-1", 409, b"", "exists"),
        ]
        for region, put_status, expected_payload_substr, expected_result in cases:
            with self.subTest(region=region, put_status=put_status):
                with mock.patch(
                    "s3_ensure_bucket.send_s3_request",
                    side_effect=[(404, b""), (put_status, b"")],
                ) as mock_send:
                    result = s3_ensure_bucket.ensure_bucket(
                        endpoint="http://127.0.0.1:9100",
                        bucket="clickhouse-backups",
                        region=region,
                        access_key="ak",
                        secret_key="sk",
                        url_style=UrlStyle.PATH,
                    )
                self.assertEqual(result, expected_result)
                self.assertEqual(mock_send.call_count, 2)
                put_payload = mock_send.call_args_list[1].kwargs["payload"]
                if expected_payload_substr:
                    self.assertIn(expected_payload_substr, put_payload)
                else:
                    self.assertEqual(put_payload, b"")

    def test_ensure_bucket_raises_on_error(self) -> None:
        with mock.patch("s3_ensure_bucket.send_s3_request", return_value=(403, b"AccessDenied")):
            with self.assertRaises(RuntimeError):
                s3_ensure_bucket.ensure_bucket(
                    endpoint="http://127.0.0.1:9100",
                    bucket="clickhouse-backups",
                    region="us-east-1",
                    access_key="ak",
                    secret_key="sk",
                    url_style=UrlStyle.PATH,
                )

    def test_main_requires_env_credentials(self) -> None:
        argv = [
            "s3_ensure_bucket.py",
            "--endpoint",
            "http://127.0.0.1:9100",
            "--bucket",
            "clickhouse-backups",
        ]
        with mock.patch.dict("os.environ", {}, clear=True), mock.patch.object(sys, "argv", argv):
            stderr_buf = io.StringIO()
            with mock.patch.object(sys, "stderr", stderr_buf):
                rc = s3_ensure_bucket.main()
        self.assertEqual(rc, 1)
        self.assertIn("S3_EFFECTIVE_ACCESS_KEY", stderr_buf.getvalue())


class TestS3ListBackups(unittest.TestCase):
    """Tests ListObjectsV2 XML parsing, pagination, size formatting, and table output."""

    def test_format_bytes(self) -> None:
        self.assertEqual(s3_list_backups._format_bytes(0), "0 B")
        self.assertEqual(s3_list_backups._format_bytes(512), "512 B")
        self.assertEqual(s3_list_backups._format_bytes(1024), "1.0 KiB")
        self.assertEqual(s3_list_backups._format_bytes(1536 * 1024), "1.5 MiB")

    def test_list_backups_paginates_and_aggregates(self) -> None:
        page1 = b"""<?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
            <IsTruncated>true</IsTruncated>
            <NextContinuationToken>tok-2</NextContinuationToken>
            <Contents>
                <Key>backups/</Key>
                <Size>0</Size>
                <LastModified>2026-12-28T01:00:00.000Z</LastModified>
            </Contents>
            <Contents>
                <Key>backups/snap-old/data.bin</Key>
                <Size>1024</Size>
                <LastModified>2026-12-27T10:00:00.000Z</LastModified>
            </Contents>
            <Contents>
                <Key>other-prefix/ignored/file</Key>
                <Size>9999</Size>
                <LastModified>2026-12-28T12:00:00.000Z</LastModified>
            </Contents>
        </ListBucketResult>"""

        page2 = b"""<?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
            <IsTruncated>false</IsTruncated>
            <Contents>
                <Key>backups/snap-old/.backup</Key>
                <Size>512</Size>
                <LastModified>2026-12-27T10:05:00.000Z</LastModified>
            </Contents>
            <Contents>
                <Key>backups/snap-new/data.bin</Key>
                <Size>2048</Size>
                <LastModified>2026-12-28T09:00:00.000Z</LastModified>
            </Contents>
        </ListBucketResult>"""

        with mock.patch(
            "s3_list_backups.send_s3_request",
            side_effect=[(200, page1), (200, page2)],
        ) as mock_send:
            summaries = s3_list_backups.list_backups(
                endpoint="http://127.0.0.1:9100",
                bucket="clickhouse-backups",
                prefix="/backups/",
                region="us-east-1",
                access_key="ak",
                secret_key="sk",
                url_style=UrlStyle.PATH,
            )

        self.assertEqual(mock_send.call_count, 2)
        self.assertEqual(
            mock_send.call_args_list[0].kwargs["query_params"],
            {"list-type": "2", "prefix": "backups/"},
        )
        self.assertEqual(
            mock_send.call_args_list[1].kwargs["query_params"],
            {"list-type": "2", "prefix": "backups/", "continuation-token": "tok-2"},
        )
        self.assertEqual(set(summaries.keys()), {"snap-old", "snap-new"})
        self.assertEqual(summaries["snap-old"].file_count, 2)
        self.assertEqual(summaries["snap-old"].total_bytes, 1536)
        self.assertEqual(summaries["snap-old"].last_modified, "2026-12-27T10:05:00.000Z")
        self.assertEqual(summaries["snap-new"].file_count, 1)
        self.assertEqual(summaries["snap-new"].total_bytes, 2048)

        stdout_buf = io.StringIO()
        with mock.patch.object(sys, "stdout", stdout_buf):
            s3_list_backups.print_table(summaries)
        lines = stdout_buf.getvalue().strip().splitlines()
        self.assertEqual(len(lines), 3)
        self.assertTrue(lines[0].startswith("NAME"))
        self.assertIn("snap-new", lines[1])
        self.assertIn("snap-old", lines[2])

    def test_print_table_empty(self) -> None:
        stdout_buf = io.StringIO()
        with mock.patch.object(sys, "stdout", stdout_buf):
            s3_list_backups.print_table({})
        self.assertEqual(stdout_buf.getvalue().strip(), "No backups found.")

    def test_list_backups_missing_bucket_raises(self) -> None:
        with mock.patch("s3_list_backups.send_s3_request", return_value=(404, b"")):
            with self.assertRaises(RuntimeError):
                s3_list_backups.list_backups(
                    endpoint="http://127.0.0.1:9100",
                    bucket="missing",
                    prefix="",
                    region="us-east-1",
                    access_key="ak",
                    secret_key="sk",
                    url_style=UrlStyle.PATH,
                )


if __name__ == "__main__":
    unittest.main()
