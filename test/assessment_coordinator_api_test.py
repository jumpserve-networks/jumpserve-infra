import base64
import hashlib
import json
from pathlib import Path
import textwrap
import types
import unittest
from unittest.mock import Mock, patch


TEMPLATE = Path(__file__).resolve().parents[1] / 'assessment-coordinator-api.yaml'
BRIDGE_CODE = textwrap.dedent(TEMPLATE.read_text().split('        ZipFile: |\n', 1)[1].split('  Api:\n', 1)[0])
ORIGIN = 'https://staging.example.com'
ROLE_PREFIX = 'arn:aws:sts::123456789012:assumed-role/Coordinator/'
BODY = '{"action":"claim_uploaded_assessment","lease_id":"fixture"}'


class AssessmentCoordinatorApiTest(unittest.TestCase):
    def setUp(self):
        self.kms = Mock()
        self.kms.sign.return_value = {'Signature': b'kms-fixture-signature'}
        self.bridge = types.ModuleType('bridge')
        with patch.dict('sys.modules', {'boto3': types.SimpleNamespace(client=lambda _: self.kms)}):
            with patch.dict('os.environ', {'FRONTEND_ORIGIN': ORIGIN}):
                exec(compile(BRIDGE_CODE, str(TEMPLATE), 'exec'), self.bridge.__dict__)
        self.env = patch.dict('os.environ', {
            'SIGNING_KEY': 'fixture',
            'COORDINATOR_STACK': 'stage',
            'ROLE_SESSION_PREFIX': ROLE_PREFIX,
        })
        self.env.start()
        self.addCleanup(self.env.stop)

    def event(self, role=ROLE_PREFIX + 'i-example', body=BODY):
        return {
            'requestContext': {'authorizer': {'iam': {'userArn': role}}},
            'headers': {'content-type': 'application/json'},
            'body': body,
        }

    def test_only_the_configured_aws_role_can_reach_the_signed_bridge(self):
        with patch.object(self.bridge, 'forward') as forward:
            for event in ({}, self.event(ROLE_PREFIX.replace('Coordinator/', 'CoordinatorCopy/')),
                          self.event(ROLE_PREFIX.replace('123456789012', '999999999999'))):
                self.assertEqual(self.bridge.handler(event, None)['statusCode'], 403)
            self.assertEqual(self.bridge.handler(self.event(body='x' * 1_500_001), None)['statusCode'], 413)
        forward.assert_not_called()

    def test_the_bridge_signs_exactly_the_bytes_forwarded_to_jumpserve(self):
        https = Mock()
        https.getresponse.return_value.status = 200
        https.getresponse.return_value.read.return_value = b'{"job":null}'
        with patch.object(self.bridge.http.client, 'HTTPSConnection', return_value=https) as connect:
            with patch.object(self.bridge.time, 'time', return_value=1798000000):
                with patch.object(self.bridge, 'metric') as metric:
                    result = self.bridge.handler(self.event(), None)
        connect.assert_called_once_with('staging.example.com', timeout=23)
        method, path = https.request.call_args.args
        self.assertEqual(method, 'POST')
        self.assertEqual(path, '/research-verification/api/assessment-results')
        self.assertEqual(https.request.call_args.kwargs['body'], BODY.encode())
        headers = https.request.call_args.kwargs['headers']
        self.assertEqual(headers['x-jumpserve-coordinator-timestamp'], '1798000000')
        self.assertEqual(base64.b64decode(headers['x-jumpserve-coordinator-signature']), b'kms-fixture-signature')
        prefix = f'jumpserve-assessment-coordinator-v1\n{ORIGIN}{path}\n1798000000\n'
        self.kms.sign.assert_called_once_with(
            KeyId='fixture', Message=hashlib.sha256((prefix + BODY).encode()).digest(),
            MessageType='DIGEST', SigningAlgorithm='ECDSA_SHA_256',
        )
        self.assertEqual(json.loads(result['body']), {'job': None})
        metric.assert_called_once_with('SuccessfulQueueActivity', 'Count', 1)

    def test_monitor_publishes_only_a_confirmed_queue_measurement(self):
        with patch.object(self.bridge, 'forward', return_value=(200, {'oldest_queued_seconds': 313})) as forward:
            with patch.object(self.bridge, 'metric') as metric:
                self.bridge.handler({'read_queue_health': True}, None)
        forward.assert_called_once_with(b'{"action":"coordinator_queue_health"}')
        metric.assert_called_once_with('OldestQueuedSeconds', 'Seconds', 313)
        with patch.object(self.bridge, 'forward', return_value=(503, {'error': 'unavailable'})):
            with self.assertRaisesRegex(RuntimeError, 'Could not measure'):
                self.bridge.handler({'read_queue_health': True}, None)


if __name__ == '__main__':
    unittest.main()
