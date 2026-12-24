"""Exercise the real worker and Git publication protocol against disposable repositories.
No Codex API calls or production pushes. The command fixtures retain invocation evidence.
"""
import base64
import ast
import copy
import contextlib
import errno
import io
import importlib.util
import json
import os
import fcntl
import socket
from unittest.mock import patch
from pathlib import Path
import select
import shlex
import signal
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
import zlib

SCRIPT = Path(__file__).resolve().parents[1] / 'HolodeckCore/Sources/HolodeckHost/Resources/shader_requests.py'
spec = importlib.util.spec_from_file_location('shader_requests', SCRIPT)
worker_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker_module)
process_module = worker_module.processes
PROCESS_SCRIPT = SCRIPT.with_name("shader_processes.py")


def png():
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 1280, 720, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress((b'\0' + b'\x44\x88\xcc' * 1280) * 720)) + chunk(b'IEND', b'')


CODEX = r'''#!/usr/bin/env python3
import json, sys
from pathlib import Path
args=sys.argv[1:]
def value(flag): return args[args.index(flag)+1]
schema_path=Path(value('--output-schema')); directory=schema_path.parent
schema=json.loads(schema_path.read_text()); prompt=sys.stdin.read()
record={'args':args,'prompt':prompt}
with (directory/'invocations.jsonl').open('a') as log: log.write(json.dumps(record)+'\n')
for i,arg in enumerate(args):
    if arg=='--image': assert Path(args[i+1]).is_file()
assert args[-2:]==['--','-']
if 'status' in schema['properties']:
    assert value('--sandbox')=='workspace-write'
    count_file=directory/'implementation-count'
    count=int(count_file.read_text())+1 if count_file.exists() else 1
    count_file.write_text(str(count))
    request=json.loads((directory/'request.json').read_text()); mode=request['prompt']
    sid='beta' if mode=='named' else 'alpha'
    if (directory/'repair.json').exists() and mode=='edit':mode='unchanged'
    kind='edited'; changed=mode!='unchanged'; status='completed'; question=''
    if mode=='ambiguous' and not (directory/'answer.json').exists():
        status='needsClarification'; changed=False; question='Edit Alpha or create a new shader?'
    elif (directory/'repair.json').exists() and mode=='new':
        sid='gamma';kind='new';Path('shaders/gamma/body.metal').write_text('REPAIRED\n')
    elif mode=='new' or not Path('shaders/alpha/body.metal').exists():
        sid='gamma';kind='new'
        Path('shaders/gamma').mkdir(exist_ok=True)
        Path('shaders/gamma/body.metal').write_text('NEW\n')
        meta=json.loads(Path('shaders/beta/metadata.json').read_text());meta['id']=sid;meta['discovery']={'tags':['fluid'],'moods':['calm'],'motion':'steady'}
        Path('shaders/gamma/metadata.json').write_text(json.dumps(meta))
        index=json.loads(Path('index.json').read_text());
        if sid not in index['shaders']: index['shaders'].append(sid)
        Path('index.json').write_text(json.dumps(index))
    elif changed:
        Path(f'shaders/{sid}/body.metal').write_text('EDIT\n')
        if mode=='helper': Path('shared/common.metal').write_text('HELPER\n')
        if mode=='repair' and count==1: Path(f'shaders/{sid}/body.metal').write_text('BAD\n')
    if status=='completed':
        index=json.loads(Path('index.json').read_text())
        if sid not in index['shaders']:index['shaders'].append(sid);Path('index.json').write_text(json.dumps(index))
    output={'status':status,'outputKind':kind,'shaderID':sid,'changed':changed,'summary':'No change necessary' if not changed else 'Implement request','approximations':['Audio approximated by time'] if mode=='approximate' else [],'question':question,'options':['Edit','Create'] if question else []}
    print(json.dumps({'type':'thread.started','thread_id':'00000000-0000-0000-0000-000000000042'}),flush=True)
else:
    assert value('--sandbox')=='read-only'
    assert 'resume' not in args
    failed = directory/'failed-review'
    fail_once=(directory/'request.json').exists() and json.loads((directory/'request.json').read_text())['prompt']=='visual-repair' and not failed.exists()
    if fail_once: failed.write_text('failed')
    output={'passed':not fail_once,'reason':'Fixture image and source review passed','evidenceDigest':schema['properties']['evidenceDigest']['enum'][0]}
Path(value('--output-last-message')).write_text(json.dumps(output))
'''
CHECKER_PIN = {'repository':'hbmartin/HolodeckShaderCheck','version':'1.0.0','interfaceVersion':1,'sourceCommit':'a'*40,'sha256':'b'*64}
TOOL = r'''#!/usr/bin/env python3
import json, os, signal, sys, time
from pathlib import Path
args = sys.argv[1:]
if args == ['--version']:
    print('holodeck-shader-tool 1.1.0'); raise SystemExit(0)
if args[:2] == ['library', 'artifact-info']:
    print(json.dumps(CHECKER_PIN)); raise SystemExit(0)
if args[:2] == ['library', 'info']:
    print(json.dumps({'interfaceVersion':1,'checkerVersion':'1.0.0'})); raise SystemExit(0)
if args[:2] == ['library', 'validate']:
    assert ('--compile' in args or '--gpu-only' in args) and '--python' in args
    fixture = Path('.fixture-validation.json')
    config = json.loads(fixture.read_text()) if fixture.exists() else {}
    if config.get('fail') or (config.get('outage') and Path(config['outage']).exists()): raise SystemExit(1)
    if config.get('signalIfEdited') and 'EDIT' in Path('shaders/alpha/body.metal').read_text(): os.kill(os.getpid(),signal.SIGTERM)
    if config.get('writeIgnoredOutput'): Path('ignored/host-output').write_text(str(time.time_ns()))
    if any('BAD' in p.read_text() for p in Path('shaders').glob('*/body.metal')): raise SystemExit(1)
    raise SystemExit(0)
Path(sys.argv[3]).write_bytes((Path(__file__).parent/'frame.png').read_bytes())
'''
TOOL = TOOL.replace('CHECKER_PIN',repr(CHECKER_PIN))
LIBRARY = '''import sys\nfrom pathlib import Path\nif any('BAD' in p.read_text() for p in Path('shaders').glob('*/body.metal')): sys.exit(1)\n'''


class ShaderRequestWorkerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.remote = self.base/'origin.git'
        self.git(self.base, 'init', '--bare', self.remote)
        self.root = self.base/'checkout'
        self.git(self.base, 'clone', self.remote, self.root)
        self.git(self.root, 'checkout', '-b', 'main')
        self.git(self.root, 'config', 'user.name', 'Request Tests')
        self.git(self.root, 'config', 'user.email', 'request-tests@example.invalid')
        (self.root/'shared').mkdir()
        for part in ('common','fragment'): (self.root/f'shared/{part}.metal').write_text(part.upper()+'\n')
        for sid in ('alpha','beta'):
            (self.root/f'shaders/{sid}').mkdir(parents=True)
            (self.root/f'shaders/{sid}/body.metal').write_text(sid.upper()+'\n')
            (self.root/f'shaders/{sid}/metadata.json').write_text(json.dumps({'id':sid,'shared':['common','fragment']}))
        (self.root/'index.json').write_text(json.dumps({'defaultShaderID':'alpha','shaders':['alpha','beta'],'collections':[]}))
        (self.root/'shader_checker.lock.json').write_text(json.dumps(CHECKER_PIN))
        (self.root/'tools').mkdir()
        (self.root/'tools/library.py').write_text(LIBRARY)
        (self.root/'tools/test_authoring.py').write_text('import unittest\nclass Tests(unittest.TestCase):\n def test_authoring(self): self.assertTrue(True)\n')
        (self.root/'authoring.json').write_text(json.dumps({"schemaVersion":1,"sourceRequirements":{"shaders/alpha/body.metal":["Author"]},"upstreamRequirements":{"source":{"license":"MIT"}},"regressionProfiles":[]}))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Baseline');self.git(self.root,'push','-u','origin','main')
        self.base_sha=self.git(self.root,'rev-parse','HEAD').strip()
        self.codex=self.base/'codex'; self.codex.write_text(CODEX); self.codex.chmod(0o755)
        self.tool=self.base/'tool';self.tool.write_text(TOOL);self.tool.chmod(0o755)
        (self.base/'frame.png').write_bytes(png())
        self.config={'repository':str(self.root),'git':shutil.which('git'),'python':sys.executable,'codex':str(self.codex),'shaderTool':str(self.tool),'model':'fixture','reasoning':'high','enabled':True}
        self.config_path=self.base/'config.json';self.config_path.write_text(json.dumps(self.config))
        self.job=self.base/'job';self.job.mkdir()
        self.request={'id':str(uuid.uuid4()),'purpose':'creative','origin':'manual','prompt':'edit','context':{'shaderID':'alpha','source':'COMMON\nALPHA\nFRAGMENT\n','sourceHash':'captured-old-version','screenshot':base64.b64encode(png()).decode()}}
        self.save_request()

    @staticmethod
    def git(cwd,*args):
        result=subprocess.run(['git',*[str(a) for a in args]],cwd=cwd,capture_output=True,text=True,check=True)
        return result.stdout

    def save_request(self): (self.job/'request.json').write_text(json.dumps(self.request))

    def run_worker(self, callback=None, accept=True, mode="run"):
        process=subprocess.Popen([sys.executable,'-u',str(SCRIPT),mode,str(self.config_path),str(self.job)],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=dict(os.environ,PYTHONDONTWRITEBYTECODE='1'))
        self.addCleanup(lambda: process.kill() if process.poll() is None else None)
        events=[]
        # TextIO buffering requires readline rather than select for every buffered JSONL event.
        while True:
            line=process.stdout.readline()
            if not line: break
            event=json.loads(line);events.append(event)
            if callback: callback(event)
            if event['event']=='preparePublication':
                process.stdin.write(json.dumps({'ok':accept})+'\n');process.stdin.flush()
        code=process.wait(timeout=30)
        stderr=process.stderr.read()
        process.stdin.close();process.stdout.close();process.stderr.close()
        if code==0: self.assertFalse(stderr,stderr)
        return code,events

    def result(self,events): return next(e['result'] for e in events if e['event']=='result')

    def invocations(self): return [json.loads(line) for line in (self.job/'invocations.jsonl').read_text().splitlines()]

    def worker_failure(self, worker):
        output = io.StringIO()
        with patch.object(worker_module, 'Worker', return_value=worker), \
                patch.object(worker_module.os, 'setsid'), patch.object(worker_module.signal, 'signal'), \
                patch.object(sys, 'argv', [str(SCRIPT), 'run', str(self.config_path), str(self.job)]), \
                contextlib.redirect_stdout(output), self.assertRaises(SystemExit) as stopped:
            worker_module.main()
        self.assertEqual(stopped.exception.code, 1)
        events = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertFalse(any(event['event'] == 'result' for event in events))
        return events[-1]

    def repair_context(self):
        invocation = next(call for call in self.invocations() if 'resume' in call['args'])
        self.assertTrue(invocation['prompt'].startswith('Repair the existing Holodeck shader candidate.'))
        return json.loads('{' + invocation['prompt'].split('\n{', 1)[1])['verificationRepair']

    def trace_tool(self, tool=TOOL):
        self.tool.write_text(tool.replace(
            "args = sys.argv[1:]",
            """args = sys.argv[1:]
trace = Path(os.environ['HOLODECK_REQUEST_DIRECTORY']) / 'checks.jsonl'
if args[:2] == ['library', 'validate']:
    check = {'phase': 'gpu' if '--gpu-only' in args else 'compile',
             'body': Path('shaders/alpha/body.metal').read_text().strip()}
elif args[0] == 'render':
    output = Path(args[2])
    check = {'phase': 'render', 'body': Path(args[1]).read_text(), 'variant': output.parent.name,
             'time': int(output.stem)}
else:
    check = None
if check:
    with trace.open('a') as log: log.write(json.dumps(check) + '\\n')
"""
        ))

    def check_trace(self):
        return [json.loads(line) for line in (self.job/'checks.jsonl').read_text().splitlines()]

    def test_edit_commit_push_and_idempotent_recovery(self):
        code,events=self.run_worker();self.assertEqual(code,0,events)
        result=self.result(events);self.assertEqual(result['outputKind'],'edited');self.assertEqual(result['shaderID'],'alpha')
        self.assertEqual(self.git(self.root,'rev-parse','origin/main').strip(),result['commitSHA'])
        self.assertIn(self.request['id'],self.git(self.root,'log','-1','--format=%B'))
        self.assertEqual(len([e for e in events if e['event']=='preparePublication']),1)
        count=len(self.invocations());code,again=self.run_worker();self.assertEqual(code,0,again)
        self.assertEqual(self.result(again)['commitSHA'],result['commitSHA']);self.assertEqual(len(self.invocations()),count)
        self.assertEqual(self.git(self.root,'rev-list','--count','origin/main').strip(),'2')

    def test_request_timing_events_pair_stages_and_identify_publication_replay(self):
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        timing = [event["timing"] for event in events if event["event"] == "timing"]
        self.assertEqual(timing[0], {"kind": "attempt", "attempt": "initial", "replay": False})
        started = [event for event in timing if event["kind"] == "begin"]
        ended = {event["id"]: event for event in timing if event["kind"] == "end"}
        self.assertEqual({event["id"] for event in started}, set(ended))
        self.assertTrue(all(event["seconds"] >= 0 for event in ended.values()))
        stage_order = [event["stage"] for event in started]
        expected = ["baselineCompile", "baselineGPU", "baselineRender", "implementation",
                    "candidateCompile", "candidateGPU", "sampleRender", "review", "commit", "push", "pushConfirmation"]
        self.assertEqual([stage for stage in stage_order if stage in expected], expected)
        self.assertEqual(next(event["pass"] for event in started if event["stage"] == "candidateCompile"), 1)
        code, replay = self.run_worker()
        self.assertEqual(code, 0, replay)
        self.assertEqual(next(event["timing"] for event in replay if event["event"] == "timing"),
                         {"kind": "attempt", "attempt": "initial", "replay": True})

    def test_absent_remote_commit_is_a_successful_recovery_probe(self):
        self.git(self.root, "commit", "--allow-empty", "-m", "Unpublished commit")
        sha = self.git(self.root, "rev-parse", "HEAD").strip()
        worker = worker_module.Worker(self.config, self.job)
        worker.timing_enabled = True
        trace = io.StringIO()

        with contextlib.redirect_stdout(trace):
            self.assertFalse(worker.confirm_publication(sha, expecting_publication=False))
            self.assertFalse(worker.confirm_publication(sha))

        events = [json.loads(line)["timing"] for line in trace.getvalue().splitlines()]
        stages = {event["id"]: event["stage"] for event in events if event["kind"] == "begin"}
        self.assertEqual({stages[event["id"]]: event["outcome"] for event in events if event["kind"] == "end"},
                         {"remoteCommitProbe": "completed", "pushConfirmation": "failed"})

    def test_lost_result_journal_after_push_does_not_duplicate_commit(self):
        code,events=self.run_worker();self.assertEqual(code,0,events)
        journal = self.job/'worker-result.json'
        completed = json.loads(journal.read_bytes())
        calls = len(self.invocations())
        journal.unlink()
        code,recovered=self.run_worker();self.assertEqual(code,0,recovered)
        self.assertEqual(self.result(recovered)['commitSHA'],self.result(events)['commitSHA'])
        self.assertEqual(self.git(self.root,'rev-list','--count','origin/main').strip(),'2')
        self.assertEqual(len(self.invocations()), calls)
        self.assertEqual(json.loads(journal.read_bytes()), completed)
        self.assertIsNone(json.loads((self.job/'checkpoint.json').read_bytes())['commitSHA'])

    def test_saved_result_replay_retires_interrupted_publication_before_activation(self):
        self.request['prompt'] = 'new'
        self.save_request()
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'prepare_publication'), \
                patch.object(worker, 'clear_candidate_checkpoint', side_effect=worker_module.WorkerInterrupted(15)), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(worker_module.WorkerInterrupted):
            worker.perform()

        result_file = self.job/'worker-result.json'
        saved = json.loads(result_file.read_text())
        self.assertEqual(saved['attemptID'], 'initial')
        checkpoint = self.job/worker_module.CANDIDATE_CHECKPOINT
        self.assertTrue(checkpoint.exists())
        backup = self.job/worker_module.PREVIOUS_CANDIDATE_CHECKPOINT
        backup.write_bytes(checkpoint.read_bytes())
        temporary = self.job/(worker_module.CANDIDATE_CHECKPOINT + '.tmp')
        temporary.write_text('partial snapshot')
        evidence = self.job/'restore-evidence'
        evidence.mkdir()
        (evidence/'partial.json.tmp').write_text('partial conflict evidence')
        calls = len(self.invocations())

        replay = worker_module.Worker(self.config, self.job)
        with patch.object(replay, 'prepare_publication'), \
                patch.object(replay, 'clear_candidate_checkpoint', side_effect=OSError(errno.EIO, 'retirement fault')):
            failure = self.worker_failure(replay)
        self.assertEqual(failure['failureKind'], 'checkoutCleanup')
        self.assertTrue(failure['recoveryRequired'])
        self.assertEqual(json.loads(result_file.read_text()), saved)
        self.assertTrue(checkpoint.exists())
        self.assertTrue(worker.owner.exists())

        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events), {key: value for key, value in saved.items() if key != 'attemptID'})
        self.assertEqual(len(self.invocations()), calls)
        self.assertFalse(any(path.exists() for path in (checkpoint, backup, temporary, evidence, worker.owner)))
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD'), self.git(self.root, 'rev-parse', 'origin/main'))

        (self.root/'shaders/gamma/body.metal').write_text('UPSTREAM\n')
        self.git(self.root, 'commit', '-am', 'Upstream changes gamma after publication')
        self.git(self.root, 'push', 'origin', 'main')
        worker_module.write(self.job/'repair.json', {'shaderID': 'gamma', 'diagnostic': 'Activation failed'})
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['shaderID'], 'gamma')
        self.assertFalse(any(event['event'] == 'log' and 'Reapplying checkpoint' in event['text'] for event in events))

    def check_activation_result_replay(self, mode):
        self.request['prompt'] = mode
        self.save_request()
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        first = self.result(events)
        repair = self.job/'repair.json'
        attempt = str(uuid.uuid4())
        worker_module.write(repair, {'attemptID': attempt, 'shaderID': first['shaderID'], 'diagnostic': 'Activation failed'})
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'prepare_publication'), \
                patch.object(worker, 'clear_candidate_checkpoint', side_effect=OSError(errno.EIO, 'retirement fault')):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertTrue(repair.exists())
        saved = json.loads((self.job/'worker-result.json').read_text())
        self.assertEqual(saved['attemptID'], attempt)
        self.assertEqual(saved['commitSHA'] == first['commitSHA'], mode == 'edit')
        calls = len(self.invocations())

        replay = worker_module.Worker(self.config, self.job)
        output = io.StringIO()
        with patch.object(replay, 'prepare_publication'), \
                patch.object(replay, 'verify_candidate', side_effect=AssertionError('reverified a saved result')), \
                contextlib.redirect_stdout(output):
            replay.perform()
        result = self.result([json.loads(line) for line in output.getvalue().splitlines()])
        self.assertEqual(result, {key: value for key, value in saved.items() if key != 'attemptID'})
        self.assertEqual(len(self.invocations()), calls)
        self.assertFalse(repair.exists())
        self.assertEqual(result['summary'].count(worker_module.REVERIFIED_SUMMARY), int(mode == 'edit'))

        if mode == 'new':
            self.codex.write_text(CODEX.replace('REPAIRED', 'REPAIRED AGAIN'))
        next_attempt = str(uuid.uuid4())
        worker_module.write(repair, {'attemptID': next_attempt, 'shaderID': first['shaderID'], 'diagnostic': 'New failure'})
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertGreater(len(self.invocations()), calls)
        self.assertEqual(json.loads((self.job/'worker-result.json').read_text())['attemptID'], next_attempt)
        self.assertEqual(self.result(events)['summary'].count(worker_module.REVERIFIED_SUMMARY), int(mode == 'edit'))

    def test_changed_activation_result_replays_after_retirement_failure(self):
        self.check_activation_result_replay('new')

    def test_unchanged_activation_result_replays_after_retirement_failure(self):
        self.check_activation_result_replay('edit')

    def test_new_named_approximate_and_unchanged(self):
        for mode in ('new','named','approximate','unchanged'):
            with self.subTest(mode=mode):
                self.git(self.root,'reset','--hard',self.base_sha);self.git(self.root,'push','--force','origin','main')
                shutil.rmtree(self.job);self.job.mkdir();self.request['prompt']=mode;self.save_request()
                code,events=self.run_worker();self.assertEqual(code,0,events);result=self.result(events)
                self.assertEqual(result['shaderID'],'gamma' if mode=='new' else 'beta' if mode=='named' else 'alpha')
                self.assertEqual(result['outputKind'],'new' if mode=='new' else 'edited')
                if mode=='approximate':self.assertTrue(result['approximations'])
                if mode=='unchanged':self.assertFalse(result['changed']);self.assertEqual(result['commitSHA'],self.base_sha)

    def new_shader_color_fixture(self, colors):
        self.request['prompt'] = 'new'
        self.save_request()
        expected_body = 'NEW\n'
        codex = CODEX.replace(
            "        Path('shaders/gamma').mkdir(exist_ok=True)",
            f"""        if count > 1:
            assert sid in json.loads(Path('index.json').read_text())['shaders']
            assert 'shaders/gamma/body.metal' in json.loads(Path('authoring.json').read_text())['sourceRequirements']
            assert Path('shaders/gamma/body.metal').read_text() == {expected_body!r}
            assert json.loads(Path('shaders/gamma/metadata.json').read_text())['colors'] == {colors!r}
        Path('shaders/gamma').mkdir(exist_ok=True)"""
        )
        self.codex.write_text(codex.replace(
            "        Path('shaders/gamma/metadata.json').write_text(json.dumps(meta))",
            f"""        meta['colors'] = {colors!r} if count == 1 else {colors[:2]!r}
        meta['name'] = 'Crème'
        Path('shaders/gamma/metadata.json').write_text(json.dumps(meta))
        authoring = json.loads(Path('authoring.json').read_text())
        authoring['sourceRequirements']['shaders/gamma/body.metal'] = []
        Path('authoring.json').write_text(json.dumps(authoring))"""
        ))
        self.tool.write_text(TOOL.replace(
            "    fixture = Path('.fixture-validation.json')",
            """    directory = Path('shaders/gamma')
    if directory.is_dir():
        metadata = directory / 'metadata.json'
        if not metadata.is_file():
            print('Missing or external asset: shaders/gamma/metadata.json', file=sys.stderr)
            raise SystemExit(1)
        if len(json.loads(metadata.read_text())['colors']) != 2:
            print('Invalid colors for gamma', file=sys.stderr)
            raise SystemExit(1)
    fixture = Path('.fixture-validation.json')"""
        ))

    def test_new_shader_trims_extra_preview_color_before_publication(self):
        colors = [[0.98, 0.38, 0.06], [0.4, 0.075, 0.08], [0.96, 0.69, 0.32]]
        self.new_shader_color_fixture(colors)

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['outputKind'], 'new')
        self.assertEqual((self.job/'implementation-count').read_text(), '1')
        self.assertEqual(self.git(self.root, 'rev-list', '--count', 'origin/main').strip(), '2')
        published_text = self.git(self.root, 'show', 'origin/main:shaders/gamma/metadata.json')
        self.assertIn('Crème', published_text)
        published = json.loads(published_text)
        self.assertEqual(published['colors'], colors[:2])
        self.assertEqual(published['discovery']['tags'], ['fluid'])
        self.assertEqual(self.git(self.root, 'show', 'origin/main:shaders/gamma/body.metal'), 'NEW\n')
        self.assertTrue(any(f'Dropped {colors[2]}' in event.get('text', '') for event in events))

    def test_mac_creation_without_reference_verifies_and_publishes(self):
        self.request['prompt'] = 'new'
        self.request['intent'] = 'createNew'
        del self.request['context']
        self.save_request()

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['shaderID'], 'gamma')
        self.assertEqual(self.result(events)['outputKind'], 'new')
        self.assertFalse((self.job/'captured.png').exists())
        implementation, review = self.invocations()
        self.assertEqual(implementation['args'].count('--image'), 0)
        self.assertEqual(review['args'].count('--image'), 3)
        self.assertIn('"capturedContext": null', review['prompt'])
        for call in (implementation, review): self.assertNotIn('reference photo', call['prompt'])

    def test_environment_name_in_comments_does_not_trigger_extra_renders(self):
        self.codex.write_text(CODEX.replace(r"'EDIT\n'", r"'EDIT // fragmentShaderWithEnvironment\n'"))
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        _, review = self.invocations()
        self.assertNotIn("night and winter noon", review["prompt"])
        self.assertEqual(review["args"].count("--image"), 7)

    def test_environment_review_pairs_synthetic_conditions_before_live_capture(self):
        self.codex.write_text(CODEX.replace(r"'EDIT\n'", r"'fragmentShaderWithEnvironment\n'"))
        self.tool.write_text(TOOL.replace("Path(sys.argv[3]).write_bytes", """
if '--report-environment' in args and 'fragmentShaderWithEnvironment' in Path(args[1]).read_text():
    print('readsEnvironment=true')
if Path(args[2]).stem in ('night', 'winter'):
    assert args[args.index('--time') + 1] == '3'
    assert '--sun-azimuth' in args and '--day-seconds' in args
    if Path(args[2]).stem == 'night':
        assert float(args[args.index('--sun-altitude') + 1]) < 0
    else:
        assert float(args[args.index('--year-fraction') + 1]) == 0
Path(sys.argv[3]).write_bytes"""))
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        implementation, review = self.invocations()
        self.assertIn("night and winter noon", review["prompt"])
        args = review["args"]
        images = [Path(value) for flag, value in zip(args, args[1:]) if flag == "--image"]
        self.assertEqual([p.stem for p in images], ["0", "3", "10", "night", "winter"] * 2 + ["captured"])
        self.assertEqual([p.parent.name for p in images[:-1]], ["before"] * 5 + ["after"] * 5)

    def test_photo_guides_implementation_and_only_the_primary_review(self):
        photo = self.job/'photo.jpg'; photo.write_bytes(b'\xff\xd8 a drawing held up to the camera')
        self.request['prompt'] = 'helper'
        self.save_request()

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        def images(call): return [value for flag, value in zip(call['args'], call['args'][1:]) if flag == '--image']
        implementation, *reviews = self.invocations()
        for call in [implementation, *reviews]:
            self.assertFalse(any(arg.startswith("service_tier=") for arg in call["args"]))
        self.assertEqual(images(implementation), [str(self.job/'captured.png'), str(photo)])
        self.assertIn('reference photo', implementation['prompt'])
        primary = [call for call in reviews if '"primary": true' in call['prompt']]
        others = [call for call in reviews if '"primary": false' in call['prompt']]
        self.assertEqual((len(primary), len(others)), (1, 1))
        self.assertEqual(images(primary[0])[-2:], [str(self.job/'captured.png'), str(photo)])
        self.assertIn('reference photo', primary[0]['prompt'])
        self.assertNotIn(str(photo), images(others[0]))
        self.assertNotIn('reference photo', others[0]['prompt'])
        encoded = base64.b64encode(photo.read_bytes()).decode()
        for call in self.invocations(): self.assertNotIn(encoded, call['prompt'])

    def test_photo_changes_only_the_primary_evidence_digest(self):
        worker = self.ignored_worker()
        (self.job/'captured.png').write_bytes(b'capture')
        worker.save(attemptID='initial')
        frame = self.base/'frame.png'
        stamps = []

        def review(prompt, schema, label, images):
            stamps.append(schema['properties']['evidenceDigest']['enum'][0])
            reply = dict(passed=True, reason='fixture', evidenceDigest=stamps[-1])
            (self.job/(label + '-reply.json')).write_text(json.dumps(reply))
            return reply

        def digests(attempt):
            stamps.clear()
            for shader_id in ('alpha', 'beta'):
                worker.review_shader(shader_id, {'before': 'before', 'after': 'after'}, {'shaderID': 'alpha'},
                                     self.job/'evidence'/f'attempt-{attempt}', {}, 'tool')
            return tuple(stamps)

        with patch.object(worker, 'codex_candidate_turn', side_effect=review), \
                patch.object(worker, 'render_sample', return_value=frame), contextlib.redirect_stdout(io.StringIO()):
            without = digests(1)
            (self.job/'photo.jpg').write_bytes(b'first')
            first = digests(2)
            (self.job/'photo.jpg').write_bytes(b'second')
            second = digests(3)
        self.assertEqual(len({without[0], first[0], second[0]}), 3)
        self.assertEqual(len({without[1], first[1], second[1]}), 1)

    def test_mac_creation_cannot_edit_its_reference(self):
        self.request['intent'] = 'createNew'
        worker = worker_module.Worker(self.config, self.job)
        worker.request = self.request
        worker.save(base=self.base_sha)
        (self.root/'shaders/alpha/body.metal').write_text('EDIT\n')

        with self.assertRaisesRegex(worker_module.CandidateError, 'must create a new shader'):
            worker.scope({'shaderID': 'alpha', 'outputKind': 'edited', 'changed': True})

    def test_mac_restore_conflict_prompt_preserves_create_intent(self):
        self.request['intent'] = 'createNew'
        worker = worker_module.Worker(self.config, self.job)
        worker.request = self.request
        worker.save(base=self.base_sha)

        prompt = worker.prompt(conflicts={"shaders/alpha/body.metal": {"retainedShaderID": "alpha"}},
                               clarifications=[])
        self.assertIn("Discard unrelated additions and continue creating the requested new shader", prompt)
        self.assertNotIn("edit the requested shader", prompt)

    def test_new_shader_invalid_palette_repairs_after_pristine_baseline(self):
        colors = [[1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 1, 1]]
        self.new_shader_color_fixture(colors)

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['shaderID'], 'gamma')
        self.assertEqual((self.job/'implementation-count').read_text(), '2')
        repair = self.repair_context()
        self.assertEqual(repair['diagnostic'].strip(), 'Invalid colors for gamma')
        self.assertIn('shaders/gamma/metadata.json', repair['changedPaths'])
        self.assertTrue(any(event.get('stage') == 'repairing' for event in events))
        self.assertFalse(any('Reapplying checkpoint requires' in event.get('text', '') for event in events))
        published = json.loads(self.git(self.root, 'show', 'origin/main:shaders/gamma/metadata.json'))
        self.assertEqual(published['colors'], colors[:2])
        self.assertEqual(self.git(self.root, 'rev-list', '--count', 'origin/main').strip(), '2')

    def test_preview_color_normalization_leaves_invalid_colors_and_existing_shaders_untouched(self):
        worker = worker_module.Worker(self.config, self.job)
        worker.save(base=self.base_sha)
        new_metadata = self.root/'shaders/gamma/metadata.json'
        new_metadata.parent.mkdir()
        for colors in (
            [[1, 0, 0], [0, 1, 0], [True, 0, 0]],
            [[1, 0, 0], [0, 1, 0], [2, 0, 0]],
            [[1, 0, 0], [0, 1, 0], [0, 1]],
        ):
            with self.subTest(colors=colors):
                source = json.dumps({'colors': colors})
                new_metadata.write_text(source)
                worker.normalize_preview_colors({'outputKind': 'new', 'shaderID': 'gamma'})
                self.assertEqual(new_metadata.read_text(), source)
        existing_metadata = self.root/'shaders/alpha/metadata.json'
        source = json.dumps({'colors': [[1, 0, 0], [0, 1, 0], [0, 0, 1]]})
        existing_metadata.write_text(source)
        worker.normalize_preview_colors({'outputKind': 'new', 'shaderID': 'alpha'})
        self.assertEqual(existing_metadata.read_text(), source)

    def test_clarification_parks_clean_then_resumes_explicit_session(self):
        self.config_path.write_text(json.dumps(dict(self.config, fastMode=True)))
        self.request['prompt']='ambiguous';self.save_request()
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertTrue(any(e['event']=='clarification' for e in events));self.assertEqual(self.git(self.root,'status','--porcelain').strip(),'')
        (self.job/'answer.json').write_text(json.dumps('Edit Alpha'))
        code,events=self.run_worker();self.assertEqual(code,0,events)
        calls = self.invocations()
        self.assertTrue(any("read-only" in call["args"] for call in calls))
        for call in calls:
            args = call["args"]
            self.assertIn('service_tier="fast"', args[:args.index("exec")])
            self.assertIn('model_reasoning_effort="high"', args)
        invocation = calls[1]
        args = invocation['args']
        self.assertEqual(args[args.index('resume')+1], '00000000-0000-0000-0000-000000000042')
        prompt = json.loads('{' + invocation['prompt'].split('\n{', 1)[1])
        self.assertEqual(prompt['answer'], 'Edit Alpha')
        self.assertIsNone(prompt['clarification'])
        self.assertEqual(prompt['clarifications'], [{'answer': 'Edit Alpha'}])

    def test_clarification_answers_carry_each_exact_question_without_a_retained_thread(self):
        self.request['prompt'] = 'ambiguous'
        self.save_request()
        self.codex.write_text(CODEX.replace(
            "    if status=='completed':",
            "    if count == 2:\n"
            "        status, changed, question = 'needsClarification', False, 'Keep the current colors?'\n"
            "    if status=='completed':"))
        checkpoint = self.job/'checkpoint.json'
        answers = [("Edit Alpha or create a new shader?", "Create"), ("Keep the current colors?", "Yes")]
        rounds = []
        for question, answer in answers:
            code, events = self.run_worker()
            self.assertEqual(code, 0, events)
            clarification = next(event for event in events if event['event'] == 'clarification')
            self.assertEqual(clarification['question'], question)
            saved = json.loads(checkpoint.read_text())
            self.assertIsNone(saved.get('outcome'))
            saved.pop('threadID')
            worker_module.write(checkpoint, saved)
            rounds.append({'answer': answer, 'question': question, 'options': clarification['options']})
            if len(rounds) == 1:
                worker_module.write(self.job/'answer.json', {'answer': answer, 'clarification': {
                    'question': question, 'options': clarification['options'],
                }})
            else:
                worker_module.write(self.job/'answer.json', {'clarifications': rounds})

        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['shaderID'], 'alpha')
        calls = [call for call in self.invocations() if 'workspace-write' in call['args']]
        self.assertEqual(len(calls), 3)
        for index, (call, (question, answer)) in enumerate(zip(calls[1:], answers), start=1):
            self.assertNotIn('resume', call['args'])
            prompt = json.loads('{' + call['prompt'].split('\n{', 1)[1])
            self.assertEqual(prompt['answer'], answer)
            self.assertEqual(prompt['clarification'], {'question': question, 'options': ['Edit', 'Create']})
            self.assertEqual(prompt['clarifications'], rounds[:index])

    def test_malformed_implementation_replies_keep_edits_and_last_completed_outcome(self):
        import textwrap

        self.request['prompt'] = 'new'
        self.save_request()
        previous = {'status': 'completed', 'outputKind': 'new', 'shaderID': 'gamma', 'summary': 'Earlier candidate'}
        worker_module.write(self.job/'checkpoint.json', {'outcome': previous})
        self.codex.write_text(CODEX.replace(
            "        Path('shaders/gamma').mkdir(exist_ok=True)",
            textwrap.indent(textwrap.dedent('''\
                if count > 1:
                    context = json.loads('{' + prompt.split('\\n{', 1)[1])
                    assert context['previousOutput']['summary'] == ('Earlier candidate' if count < 4 else 'Implement request')
                    assert (context['verificationRepair'] or {}).get('phase') == ('compile' if count >= 4 else None)
                    if count == 4:
                        assert context['implementationReplyDiagnostic'] is None
                        assert Path('shaders/gamma/body.metal').read_bytes() == b'BAD\\n'
                    else:
                        assert 'Codex implementation reply' in context['implementationReplyDiagnostic']
                        assert Path('shaders/gamma/body.metal').read_bytes() == b'NEW\\n'
                    assert json.loads(Path('shaders/gamma/metadata.json').read_text())['id'] == 'gamma'
                    assert 'gamma' in json.loads(Path('index.json').read_text())['shaders']
                Path('shaders/gamma').mkdir(exist_ok=True)
            '''), '        ').rstrip()).replace(
                "    print(json.dumps({'type':'thread.started'",
                "    invalid = {1: [], 2: {'status': 'needsClarification', 'options': []}, 4: None, 5: {'status':'unknown'}}\n"
                "    assert count <= 6\n"
                "    if count == 3: Path('shaders/gamma/body.metal').write_text('BAD\\n')\n"
                "    if count in invalid: output = invalid[count]\n"
                "    print(json.dumps({'type':'thread.started'"))

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual((self.job/'implementation-count').read_text(), '6')
        self.assertEqual(self.result(events)['shaderID'], 'gamma')
        self.assertEqual(self.git(self.root, 'show', 'origin/main:shaders/gamma/body.metal'), 'NEW\n')
        self.assertEqual(sum('Repairing Codex reply: The Codex implementation reply' in e.get('text', '') for e in events), 4)

    def test_invalid_ids_use_the_durable_reply_allowance(self):
        self.codex.write_text(CODEX.replace("    print(json.dumps({'type':'thread.started'",
                                            "    assert count <= 3\n"
                                            "    output['shaderID'] = 'INVALID_ID'\n"
                                            "    print(json.dumps({'type':'thread.started'"))
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'malformedImplementationReply')
        self.assertIn('valid catalog ID', events[-1]['message'])
        state = json.loads((self.job/worker_module.REPLY_STATE).read_text())
        self.assertEqual(state['count'], 3)
        self.assertEqual((self.job/'implementation-count').read_text(), '3')

    def test_missing_codex_session_restarts_only_the_implementation_once(self):
        previous = '00000000-0000-0000-0000-000000000011'
        worker_module.write(self.job/'checkpoint.json', {'threadID': previous})
        self.codex.write_text(CODEX.replace("schema_path=Path", """if 'resume' in args and args[args.index('resume') + 1].endswith('011'):
    with Path(value('--output-schema')).with_name('missing-session').open('a') as log:
        print(args[args.index('resume') + 1], file=log)
    print('No session found for ' + args[args.index('resume') + 1], file=sys.stderr)
    raise SystemExit(1)
schema_path=Path"""))
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual((self.job/'missing-session').read_text().splitlines(), [previous])
        implementation = [call for call in self.invocations() if 'workspace-write' in call['args']]
        self.assertEqual(len(implementation), 1)
        self.assertNotIn('resume', implementation[0]['args'])
        self.assertNotEqual(json.loads((self.job/'checkpoint.json').read_bytes())['threadID'], previous)

    def test_unsupported_model_parks_its_candidate_without_blocking_the_checkout(self):
        self.codex.write_text(CODEX.replace("    if status=='completed':", """    print(json.dumps(dict(type='error', code='model_not_found', message='Model fixture is unavailable')), flush=True)
    raise SystemExit(1)
    if status=='completed':"""))
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'requestFailedWithFilesRetained')
        self.assertFalse(events[-1]['recoveryRequired'])
        self.assertIn('Choose a supported model', events[-1]['message'])
        self.assertIn(b'+EDIT', worker_module.Worker(self.config, self.job).read_candidate_checkpoint()[0])
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), '')
        self.assertFalse((self.root/'.git/holodeck-request-owner.json').exists())

    def test_clarification_at_round_limit_keeps_full_history_and_parks_candidate(self):
        history = [{"answer": f"Answer {i}", "question": f"Question {i}", "options": []}
                   for i in range(worker_module.CLARIFICATION_ROUNDS)]
        answer = self.job/'answer.json'
        worker_module.write(answer, {"clarifications": history})
        original = answer.read_bytes()
        self.codex.write_text(CODEX.replace("    if status=='completed':",
                                            "    status, question = 'needsClarification', 'Again?'\n    if status=='completed':"))

        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'clarificationLimit')
        self.assertFalse(any(event['event'] == 'clarification' for event in events))
        self.assertEqual(answer.read_bytes(), original)
        prompt = self.invocations()[0]['prompt']
        self.assertIn('Complete the request from the existing answers', prompt)
        self.assertEqual(json.loads('{' + prompt.split('\n{', 1)[1])['clarifications'], history)
        self.assertIn(b'+EDIT', worker_module.Worker(self.config, self.job).read_candidate_checkpoint()[0])
        self.assertEqual(self.git(self.root, 'status', '--porcelain').strip(), '')

    def test_oversized_and_overbudget_legacy_history_stays_off_the_prompt(self):
        answer = self.job/'answer.json'
        for size in (worker_module.CLARIFICATION_TEXT_BYTES + 1, worker_module.CLARIFICATION_FILE_BYTES + 1):
            with self.subTest(size=size):
                worker_module.write(answer, "x" * size)
                original = answer.read_bytes()
                code, events = self.run_worker()
                self.assertEqual(code, 1, events)
                self.assertEqual(events[-1]['failureKind'], 'clarificationLimit')
                self.assertFalse((self.job/'invocations.jsonl').exists())
                self.assertEqual(answer.read_bytes(), original)

    def test_malformed_reply_limit_survives_interruption_and_explicit_retry(self):
        self.request['prompt'] = 'new'
        self.save_request()
        operation = str(uuid.uuid4())
        self.config['workerOperationID'] = operation
        self.config_path.write_text(json.dumps(self.config))
        self.codex.write_text(CODEX.replace("Path(value('--output-last-message')).write_text(json.dumps(output))", """
if 'status' in schema['properties'] and count <= 3:
    if count == 1: Path(value('--output-last-message')).write_text('{')
    if count == 2: Path(value('--output-last-message')).write_text('[]')
else:
    Path(value('--output-last-message')).write_text(json.dumps(output))
"""))
        worker = worker_module.Worker(self.config, self.job)
        save_patch = worker.save_patch
        reply_path = self.job / worker_module.REPLY_STATE

        def interrupt_after_first():
            save_patch()
            raise worker_module.WorkerInterrupted(15)

        with patch.object(worker, 'save_patch', side_effect=interrupt_after_first), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(worker_module.WorkerInterrupted):
            worker.perform()
        restarted = worker_module.Worker(self.config, self.job)
        self.assertEqual(json.loads(reply_path.read_text())['count'], 1)
        git = restarted.git

        def interrupt_exhausted_cleanup(*args, **kwargs):
            result = git(*args, **kwargs)
            failures = json.loads(reply_path.read_text())
            if args[:3] == ('read-tree', '--reset', '-u') and failures.get('count') == 3:
                raise worker_module.WorkerInterrupted(15)
            return result

        with patch.object(restarted, 'git', side_effect=interrupt_exhausted_cleanup), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(worker_module.WorkerInterrupted):
            restarted.perform()
        self.assertTrue(restarted.owner.exists())
        self.assertEqual(json.loads(reply_path.read_text())['operationID'], operation)
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'malformedImplementationReply')
        self.assertFalse(events[-1]['retryable'])
        self.assertIn('reply is missing', events[-1]['message'])
        self.assertFalse(restarted.owner.exists())
        self.assertEqual(self.git(self.root, 'status', '--porcelain').strip(), '')
        saved_patch, additions, _ = restarted.read_candidate_checkpoint()
        self.assertIn(b'gamma', saved_patch)
        self.assertEqual(additions['shaders/gamma/body.metal'][0], b'NEW\n')
        self.assertEqual((self.job/'implementation-count').read_text(), '3')

        self.config['workerOperationID'] = str(uuid.uuid4())
        self.config_path.write_text(json.dumps(self.config))
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['shaderID'], 'gamma')
        self.assertEqual((self.job/'implementation-count').read_text(), '4')

    def test_commit_failure_reports_stdout_and_retains_verified_candidate(self):
        git = self.config['git']
        wrapper = self.base/'commit-failure'
        wrapper.write_text(f"#!{sys.executable}\nimport os, sys\n"
                           "if sys.argv[3] == 'commit':\n"
                           "    print('nothing to commit')\n"
                           "    sys.exit(23)\n"
                           f"os.execv({git!r}, [{git!r}, *sys.argv[1:]])\n")
        wrapper.chmod(0o755)
        self.config['git'] = str(wrapper)
        worker_module.write(self.config_path, self.config)

        code, events = self.run_worker()

        self.assertEqual(code, 1, events)
        failure = events[-1]
        self.assertEqual(failure['failureKind'], 'requestFailedWithFilesRetained')
        self.assertIn('git commit exited with status 23', failure['message'])
        self.assertIn('stdout:\nnothing to commit', failure['message'])
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), self.base_sha)
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), '')
        worker = worker_module.Worker(self.config, self.job)
        snapshot = worker.candidate_checkpoint_record()
        self.assertEqual(base64.b64decode(snapshot['verifiedFiles']['shaders/alpha/body.metal']), b'EDIT\n')
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.base_sha)

    def test_codex_exit_preserves_candidate_for_recovery(self):
        self.codex.write_text(CODEX.replace("if status=='completed':",
                                            "raise SystemExit(23)\n    if status=='completed':", 1))
        worker = worker_module.Worker(self.config, self.job)
        failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn('Codex implementation failed (23)', failure['message'])
        self.assertIn(b'+EDIT', worker.read_candidate_checkpoint()[0])
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_bytes(), b'EDIT\n')
        self.codex.write_text(CODEX)
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.git(self.root, 'show', 'origin/main:shaders/alpha/body.metal'), 'EDIT\n')

    def test_codex_exit_and_checkpoint_failure_both_reach_the_host(self):
        worker = worker_module.Worker(self.config, self.job)
        run_git = worker.git
        edit = self.root/'shaders/alpha/body.metal'

        def codex(*args, **kwargs):
            edit.write_bytes(b'LIVE EDIT\n')
            raise worker_module.OperationalError('Original Codex diagnostic')

        def git(*args, **kwargs):
            if args[:2] == ('diff', '--binary'):
                raise worker_module.OperationalError('Git diff diagnostic')
            return run_git(*args, **kwargs)

        with patch.object(worker, 'codex', side_effect=codex), patch.object(worker, 'git', side_effect=git):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn('Original Codex diagnostic', failure['message'])
        self.assertIn('Git diff diagnostic', failure['message'])
        self.assertEqual(edit.read_bytes(), b'LIVE EDIT\n')
        self.assertTrue(worker.owner.exists())

    def test_malformed_upstream_metadata_preserves_checkpoint(self):
        self.assert_upstream_metadata_preserves_checkpoint(b'{"id":"beta"}', 'invalid or missing shared')

    def test_nested_upstream_metadata_preserves_checkpoint(self):
        self.assert_upstream_metadata_preserves_checkpoint(b'[' * 2000 + b'0' + b']' * 2000, 'nested JSON', nested=True)

    def assert_upstream_metadata_preserves_checkpoint(self, invalid, diagnostic, *, nested=False):
        worker = worker_module.Worker(self.config, self.job)
        worker.save(base=self.base_sha)
        name = 'shaders/alpha/body.metal'
        (self.root/name).write_bytes(b'EDIT\n')
        worker.save_patch()
        self.git(self.root, 'restore', '--', name)
        (self.root/'shaders/beta/metadata.json').write_bytes(invalid)
        self.git(self.root, 'commit', '-am', 'Malformed checkout metadata')

        decoding = self.decoder_with_recursion(invalid) if nested else contextlib.nullcontext()
        with patch.object(worker, 'codex', side_effect=AssertionError('Unexpected writable call')), decoding:
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn('shaders/beta/metadata.json: ' + diagnostic, failure['message'])
        self.assertIn(b'+EDIT', worker.read_candidate_checkpoint()[0])
        with contextlib.redirect_stdout(io.StringIO()):
            worker.clean()
        self.git(self.root, 'revert', '--no-edit', 'HEAD')
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.git(self.root, 'show', 'origin/main:' + name), 'EDIT\n')

    @staticmethod
    def decoder_with_recursion(value):
        decode = json.loads

        def loads(data, *args, **kwargs):
            if data == value:
                raise RecursionError('nested JSON')
            return decode(data, *args, **kwargs)

        return patch.object(json, 'loads', side_effect=loads)

    def test_nested_clarification_history_preserves_restored_candidate(self):
        self.assert_nested_journal_preserves_candidate('answer.json', park=True, diagnostic='clarification history')

    def test_nested_reply_journal_preserves_owned_candidate(self):
        self.assert_nested_journal_preserves_candidate(worker_module.REPLY_STATE, park=False,
                                                       diagnostic=worker_module.REPLY_STATE)

    def assert_nested_journal_preserves_candidate(self, name, *, park, diagnostic):
        worker = self.ignored_worker()
        edit = self.root/'shaders/alpha/body.metal'
        edit.write_bytes(b'LIVE EDIT\n')
        worker.save_patch()
        if park:
            worker.park_checkpoint()
        nested = b'[' * 2000 + b'0' + b']' * 2000
        (self.job/name).write_bytes(nested)
        with self.decoder_with_recursion(nested):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn(diagnostic, failure['message'])
        self.assertIn('nested JSON', failure['message'])
        self.assertIn(b'+LIVE EDIT', worker.read_candidate_checkpoint()[0])
        self.assertEqual(edit.read_bytes(), b'LIVE EDIT\n')
        self.assertTrue(worker.owner.exists())

    def test_confirmation_fetch_replays_a_successful_push(self):
        self.assert_recovers_confirmation_failure(push_rejected=False)

    def test_confirmation_fetch_preserves_a_rejected_push(self):
        self.assert_recovers_confirmation_failure(push_rejected=True)

    def assert_recovers_confirmation_failure(self, *, push_rejected):
        worker = worker_module.Worker(self.config, self.job)
        run_git = worker.git

        def git(*args, **kwargs):
            if args[0] == 'fetch' and worker.checkpoint.get('commitSHA'):
                raise worker_module.OperationalError('Cannot contact origin')
            if push_rejected and args[:2] == ('push', 'origin'):
                return subprocess.CompletedProcess(args, 1, stdout='!\tHEAD:refs/heads/main\t[remote rejected] (hook declined)', stderr='')
            return run_git(*args, **kwargs)

        with patch.object(worker, 'git', side_effect=git), patch.object(worker, 'prepare_publication'):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        sha = worker.checkpoint['commitSHA']
        self.assertIn(sha, failure['message'])
        self.assertIn(b'+EDIT', worker.read_candidate_checkpoint()[0])
        self.assertTrue(worker.owner.exists())
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), sha)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.base_sha if push_rejected else sha)
        code, events = self.run_worker()
        if push_rejected:
            self.assertEqual(code, 1, events)
            self.assertEqual(events[-1]['failureKind'], 'requestFailedWithFilesRetained')
            self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.base_sha)
            self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), sha)
        else:
            self.assertEqual(code, 0, events)
            self.assertEqual(self.result(events)['commitSHA'], sha)
        self.assertFalse(any(e.get('timing', {}).get('stage') == 'push' for e in events))
        self.assertEqual((self.job/'implementation-count').read_text(), '1')
        self.assertEqual(sum('read-only' in call['args'] for call in self.invocations()), 1)

    def offline_git(self, worker, *, push_failures, fetch_fails=False, push_error='fatal: Could not resolve host: github.com'):
        """Fail pushes, and optionally fetches, the way Git does without a network or push access."""
        run_git = worker.git
        remaining = [push_failures]

        def git(*args, **kwargs):
            if args[0] == 'fetch' and fetch_fails and worker.checkpoint.get('commitSHA'):
                raise worker_module.OperationalError('Could not resolve host')
            if args[0] == 'push' and remaining[0]:
                remaining[0] -= 1
                return subprocess.CompletedProcess(args, 128, stdout='', stderr=push_error)
            return run_git(*args, **kwargs)

        return patch.object(worker, 'git', side_effect=git)

    def test_outage_during_push_is_pushed_again_by_recovery(self):
        worker = worker_module.Worker(self.config, self.job)
        with self.offline_git(worker, push_failures=1, fetch_fails=True), patch.object(worker, 'prepare_publication'):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn('Retry Recovery', failure['message'])
        sha = worker.checkpoint['commitSHA']
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.base_sha)

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['commitSHA'], sha)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), sha)
        self.assertEqual((self.job/'implementation-count').read_text(), '1')

    def test_brief_push_failure_is_retried_before_failing_the_request(self):
        worker = worker_module.Worker(self.config, self.job)
        with self.offline_git(worker, push_failures=1), patch.object(worker, 'prepare_publication'), \
                contextlib.redirect_stdout(io.StringIO()):
            worker.perform()
        sha = worker.previous_publication()['commitSHA']
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), sha)
        self.assertIsNone(worker.checkpoint['pushResult'])

    def test_push_without_credentials_is_pushed_again_by_recovery(self):
        # Credentials that can read but not push let the confirming fetch succeed.
        worker = worker_module.Worker(self.config, self.job)
        with self.offline_git(worker, push_failures=2, push_error='fatal: Authentication failed for origin'), \
                patch.object(worker, 'prepare_publication'):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn('Authentication failed', failure['message'])
        self.assertIn('Retry Recovery', failure['message'])
        sha = worker.checkpoint['commitSHA']
        self.assertIn(sha, failure['message'])
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), sha)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.base_sha)

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['commitSHA'], sha)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), sha)
        self.assertEqual((self.job/'implementation-count').read_text(), '1')

    def test_save_during_fetch_is_never_owned(self):
        worker = worker_module.Worker(self.config, self.job)
        fetch = worker.fetch_main
        shader = self.root/'shaders/alpha/body.metal'

        def save_during_fetch():
            tip = fetch()
            shader.write_text('USER EDIT\n')
            return tip

        with patch.object(worker, 'fetch_main', side_effect=save_during_fetch):
            self.assertIn('uncommitted changes', self.worker_failure(worker)['message'])
        self.assertEqual(shader.read_text(), 'USER EDIT\n')
        self.assertFalse(worker.owner.exists())

    def test_save_after_clean_status_survives_failed_baseline_inspection(self):
        worker = worker_module.Worker(self.config, self.job)
        shader = self.root/'shaders/alpha/body.metal'
        run_git = worker.git

        def git(*args, **kwargs):
            result = run_git(*args, **kwargs)
            if args[0] == 'status' and not result.strip():
                self.assertFalse(worker.owner.exists())
                shader.write_bytes(b'USER EDIT\n')
            return result

        with patch.object(worker, 'git', side_effect=git):
            self.assertIn('checkout bytes differ', self.worker_failure(worker)['message'])
        self.assertEqual(shader.read_bytes(), b'USER EDIT\n')
        self.assertFalse(worker.owner.exists())

    def test_save_during_validation_stops_before_restoration(self):
        worker = worker_module.Worker(self.config, self.job)
        note = self.root/'local-notes'
        with patch.object(worker, 'validate_baseline', side_effect=lambda: note.write_text('keep')):
            failure = self.worker_failure(worker)
        self.assertIn('External edits were preserved', failure['message'])
        self.assertEqual(failure['failureKind'], 'operational')
        self.assertFalse(failure['recoveryRequired'], 'A new request has nothing to recover')
        self.assertEqual(note.read_text(), 'keep')
        self.assertFalse(worker.owner.exists())

    def test_failed_claim_of_a_new_request_needs_no_recovery(self):
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'validate_baseline'), \
                patch.object(worker, 'mark_checkout', side_effect=OSError('ownership write failed')):
            failure = self.worker_failure(worker)
        self.assertIn('ownership write failed', failure['message'])
        self.assertFalse(failure['recoveryRequired'])

    def test_save_during_candidate_probe_keeps_the_candidate_for_recovery(self):
        worker = self.ignored_worker()
        worker.save(attemptID='initial', outcome={'shaderID': 'alpha'})
        worker_module.write(self.job/'baseline-workspace.json', worker.candidate_manifest(compare_baseline=False))
        shader = self.root/'shaders/alpha/body.metal'
        shader.write_bytes(b'CANDIDATE\n')
        note = self.root/'local-notes'
        failure = worker_module.VerificationError('new GPU failure', command=['unused'], phase='gpu')
        with patch.object(worker, 'probe_candidate_failure', side_effect=lambda repair: note.write_text('keep')), \
                self.assertRaisesRegex(worker_module.CleanupError, 'Retry Recovery.*External edits were preserved'):
            worker.remember_verification_failure(failure, {'shaderID': 'alpha'}, 'verification')
        self.assertEqual(note.read_text(), 'keep')
        self.assertFalse(worker.owner.exists())
        self.assertIn(b'+CANDIDATE', worker.read_candidate_checkpoint()[0])

    def test_tracked_save_after_final_status_survives_checkout_claim(self):
        worker = worker_module.Worker(self.config, self.job)
        shader = self.root/'shaders/alpha/body.metal'
        run_git = worker.git

        def git(*args, **kwargs):
            result = run_git(*args, **kwargs)
            if args[0] == 'status' and worker.owner.exists() and not result.strip():
                shader.write_bytes(b'USER EDIT\r\n')
            return result

        with patch.object(worker, 'git', side_effect=git):
            self.assertIn('External edits were preserved', self.worker_failure(worker)['message'])
        self.assertEqual(shader.read_bytes(), b'USER EDIT\r\n')
        self.assertFalse(worker.owner.exists())

    def test_recovery_releases_inspection_without_resetting_edits(self):
        worker = worker_module.Worker(self.config, self.job)
        worker.request = self.request
        worker.mark_checkout(parked=True, inspecting=True)
        shader = self.root/'shaders/alpha/body.metal'
        shader.write_bytes(b'USER EDIT\n')
        restarted = worker_module.Worker(self.config, self.job)
        restarted.request = self.request
        self.assertFalse(restarted.clean())
        self.assertEqual(shader.read_bytes(), b'USER EDIT\n')
        self.assertFalse(worker.owner.exists())

    def test_failed_ownership_write_keeps_parked_candidate_for_recovery(self):
        worker = self.ignored_worker()
        shader = self.root/'shaders/alpha/body.metal'
        shader.write_bytes(b'CANDIDATE\n')
        worker.park()
        mark = worker.mark_checkout

        def fail_promotion(*, parked, inspecting=False):
            if not inspecting:
                raise OSError('ownership write failed')
            mark(parked=parked, inspecting=True)

        with patch.object(worker, 'perform', side_effect=worker.synchronize), \
                patch.object(worker, 'mark_checkout', side_effect=fail_promotion):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn('ownership write failed', failure['message'])
        self.assertIn(b'+CANDIDATE', worker.read_candidate_checkpoint()[0])
        with contextlib.redirect_stdout(io.StringIO()):
            worker.synchronize()
        self.assertEqual(shader.read_bytes(), b'CANDIDATE\n')

    def test_failed_claim_directory_sync_preserves_later_edits_on_retry(self):
        worker = self.ignored_worker()
        shader = self.root/'shaders/alpha/body.metal'
        shader.write_bytes(b'CANDIDATE\n')
        worker.park()
        sync = worker_module.sync_directory

        def fail_promoted_marker(path):
            if path == worker.owner.parent and not worker.owned_record().get('inspecting'):
                raise OSError('directory sync failed')
            sync(path)

        with patch.object(worker_module, 'sync_directory', side_effect=fail_promoted_marker):
            with contextlib.redirect_stdout(io.StringIO()), \
                    self.assertRaisesRegex(worker_module.CleanupError, 'directory sync failed'):
                worker.synchronize()
        self.assertFalse(worker.owner.exists())
        shader.write_bytes(b'USER EDIT\n')
        with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(worker_module.CleanupError, 'uncommitted'):
            worker.synchronize()
        self.assertEqual(shader.read_bytes(), b'USER EDIT\n')
        self.assertIn(b'+CANDIDATE', worker.read_candidate_checkpoint()[0])

    def test_push_refusal_requires_main_ref_status(self):
        self.assertTrue(worker_module.main_ref_rejected('!\tHEAD:refs/heads/main\t[rejected] (fetch first)'))
        self.assertFalse(worker_module.main_ref_rejected('!\tHEAD:refs/heads/main\t[remote failure] (lost connection)'))
        self.assertFalse(worker_module.main_ref_rejected('!\tHEAD:refs/tags/main\t[remote rejected] (hook declined)'))

    def test_branch_switch_at_same_commit_prevents_checkout_claim(self):
        worker = worker_module.Worker(self.config, self.job)
        run_git = worker.git

        def git(*args, **kwargs):
            result = run_git(*args, **kwargs)
            if args[0] == 'status':
                self.git(self.root, 'switch', '-c', 'other')
            return result

        with patch.object(worker, 'git', side_effect=git):
            self.assertIn('checkout changed during the request', self.worker_failure(worker)['message'])
        self.assertFalse(worker.owner.exists())
        self.assertEqual(self.git(self.root, 'branch', '--show-current').strip(), 'other')

    def test_legacy_ref_refusal_stays_terminal(self):
        sha = self.commit_without_publishing()
        worker = worker_module.Worker(self.config, self.job)
        worker.save(pushResult={'sha': sha, 'rejected': True, 'diagnostic': '[remote rejected] protected branch'})
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'requestFailedWithFilesRetained')
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.base_sha)

    def test_legacy_push_failure_retries_authentication(self):
        sha = self.commit_without_publishing()
        worker = worker_module.Worker(self.config, self.job)
        worker.save(pushResult={'sha': sha, 'rejected': True, 'diagnostic': 'fatal: Authentication failed'})
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), sha)

    def test_success_without_confirmation_remains_retryable(self):
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'confirm_publication', return_value=False), patch.object(worker, 'prepare_publication'):
            self.assertTrue(self.worker_failure(worker)['recoveryRequired'])
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['commitSHA'], worker.checkpoint['commitSHA'])

    def test_push_timeout_after_acceptance_is_confirmed(self):
        worker = worker_module.Worker(self.config, self.job)
        run_git = worker.git

        def git(*args, **kwargs):
            result = run_git(*args, **kwargs)
            if args[0] == 'push':
                raise subprocess.TimeoutExpired('git push', 60)
            return result

        with patch.object(worker, 'git', side_effect=git), patch.object(worker, 'prepare_publication'), \
                contextlib.redirect_stdout(io.StringIO()):
            worker.perform()
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), worker.previous_publication()['commitSHA'])

    def test_another_fetch_does_not_hide_a_published_commit(self):
        for attempt in ('push', 'redelivery'):
            worker = worker_module.Worker(self.config, self.job)
            run_git = worker.git

            def git(*args, **kwargs):
                result = run_git(*args, **kwargs)
                if args[0] == 'fetch':
                    # A slower editor fetch, answered before the push, finishes as soon as the worker's fetch ends.
                    run_git('update-ref', 'refs/remotes/origin/main', self.base_sha)
                    (self.root/'.git/FETCH_HEAD').write_text(f"{self.base_sha}\t\tbranch 'authoring' of origin\n")
                return result

            with self.subTest(attempt=attempt), patch.object(worker, 'git', side_effect=git), \
                    patch.object(worker, 'prepare_publication'), contextlib.redirect_stdout(io.StringIO()):
                worker.perform()
                self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), worker.previous_publication()['commitSHA'])

    def test_a_locked_packed_refs_file_does_not_stop_a_request(self):
        # A background gc holds this lock, and a crashed Git process leaves it behind.
        (self.root/'.git/packed-refs.lock').touch()
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.result(events)['commitSHA'])

    def test_commit_that_lands_before_a_timeout_is_published(self):
        worker = worker_module.Worker(self.config, self.job)
        run_git = worker.git

        def git(*args, **kwargs):
            result = run_git(*args, **kwargs)
            if args[0] == 'commit':
                raise subprocess.TimeoutExpired('git commit', 60)
            return result

        with patch.object(worker, 'git', side_effect=git), patch.object(worker, 'prepare_publication'), \
                contextlib.redirect_stdout(io.StringIO()):
            worker.perform()
        sha = worker.previous_publication()['commitSHA']
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD^').strip(), self.base_sha)
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), sha)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), sha)

    def test_unrecognized_commit_blocks_recovery_only_until_the_branch_is_restored(self):
        worker = worker_module.Worker(self.config, self.job)
        run_git = worker.git

        def git(*args, **kwargs):
            if args[0] == 'commit':
                run_git('commit', '-m', 'Commit without the request ID')
                raise subprocess.TimeoutExpired('git commit', 60)
            return run_git(*args, **kwargs)

        with patch.object(worker, 'git', side_effect=git), patch.object(worker, 'prepare_publication'):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn(f'Recovery needs branch main at {self.base_sha}', failure['message'])
        self.git(self.root, 'reset', '--soft', self.base_sha)
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)

    def commit_without_publishing(self):
        """Leave a verified commit whose push never completed, as an interruption would."""
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'push_verified_commit', side_effect=worker_module.CleanupError('Interrupted push')), \
                patch.object(worker, 'prepare_publication'):
            self.assertTrue(self.worker_failure(worker)['recoveryRequired'])
        sha = worker.checkpoint['commitSHA']
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), sha)
        self.name_job_after_request()
        return sha

    def name_job_after_request(self):
        """The host names each request folder after its request, and discarding relies on it."""
        directory = self.base/self.request['id']
        self.job.rename(directory)
        self.job = directory
        owner = self.root/'.git/holodeck-request-owner.json'
        if owner.exists():
            owner.write_text(json.dumps({**json.loads(owner.read_text()), 'directory': str(directory)}))

    def discard_leaving_commit(self, sha, state='is not on origin/main'):
        head, status = self.git(self.root, 'rev-parse', 'HEAD'), self.git(self.root, 'status', '--porcelain')
        code, events = self.run_worker(mode='discard')
        self.assertEqual(code, 0, events)
        self.assertEqual(events[-1]['event'], 'discarded')
        self.assertIn(f'Commit {sha} {state}. If main still has it', events[-1]['message'])
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD'), head)
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), status)

    def run_next_request(self, prompt):
        self.job = self.base/'next-request'
        self.job.mkdir()
        self.request.update(id=str(uuid.uuid4()), prompt=prompt)
        self.save_request()
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        return self.git(self.remote, 'rev-list', 'main').split()

    def test_discard_names_an_unpublished_commit_for_the_user_to_remove(self):
        self.request['prompt'] = 'new'
        self.save_request()
        sha = self.commit_without_publishing()
        self.discard_leaving_commit(sha)
        self.assertFalse((self.root/'.git/holodeck-request-owner.json').exists())
        self.assertTrue((self.root/'shaders/gamma').exists())
        self.discard_leaving_commit(sha)

        self.git(self.root, 'reset', '--keep', self.base_sha)
        self.assertNotIn(sha, self.run_next_request('edit'))

    def test_next_request_publishes_a_discarded_commit_left_on_the_branch(self):
        sha = self.commit_without_publishing()
        self.discard_leaving_commit(sha)
        self.assertIn(sha, self.run_next_request('new'))

    def leave_refused_commit(self):
        """Fail a request on a refused push, which releases the checkout but keeps the commit."""
        hook = self.remote/'hooks/pre-receive'
        hook.parent.mkdir(exist_ok=True)
        hook.write_text('#!/bin/sh\nexit 1\n')
        hook.chmod(0o755)
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'requestFailedWithFilesRetained')
        sha = self.git(self.root, 'rev-parse', 'HEAD').strip()
        self.assertNotEqual(sha, self.base_sha)
        self.assertIn(sha, events[-1]['message'])
        self.name_job_after_request()
        return sha

    def test_discard_preserves_a_commit_that_origin_refused(self):
        # The host stopped before recording the refusal, then access was revoked.
        sha = self.leave_refused_commit()
        (self.root/'shaders/beta/body.metal').write_text('UNCOMMITTED\n')
        self.discard_leaving_commit(sha)
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_text(), 'EDIT\n')
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), ' M shaders/beta/body.metal\n')

    def test_discard_leaves_another_requests_ownership_alone(self):
        sha = self.leave_refused_commit()
        owner = self.root/'.git/holodeck-request-owner.json'
        owner.write_text(json.dumps({'id': str(uuid.uuid4()), 'directory': str(self.base/'other-request'), 'checkpointParked': False}))
        saved = owner.read_bytes()
        self.discard_leaving_commit(sha)
        self.assertEqual(owner.read_bytes(), saved)

    def test_discard_names_the_recorded_branch_after_a_switch(self):
        sha = self.commit_without_publishing()
        self.git(self.root, 'switch', '-c', 'other', self.base_sha)
        self.discard_leaving_commit(sha)
        self.assertEqual(self.git(self.root, 'rev-parse', 'main').strip(), sha)

    def test_discard_keeps_newer_work_on_top_of_the_commit(self):
        sha = self.commit_without_publishing()
        (self.root/'shaders/beta/body.metal').write_text('NEWER\n')
        self.git(self.root, 'commit', '-am', 'Newer work')
        self.discard_leaving_commit(sha)
        self.assertEqual((self.root/'shaders/beta/body.metal').read_text(), 'NEWER\n')

    def test_discard_of_a_commit_finishes_offline(self):
        sha = self.commit_without_publishing()
        self.git(self.root, 'remote', 'set-url', 'origin', self.base/'unreachable')
        self.discard_leaving_commit(sha, state='could not be checked against origin/main')

    def test_discard_without_a_commit_works_offline(self):
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'prepare_publication', side_effect=worker_module.CleanupError('Interrupted preparation')):
            self.assertTrue(self.worker_failure(worker)['recoveryRequired'])
        self.name_job_after_request()
        self.git(self.root, 'remote', 'set-url', 'origin', self.base/'unreachable')
        code, events = self.run_worker(mode='discard')
        self.assertEqual(code, 0, events)
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), self.base_sha)
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), '')

    def test_discard_keeps_a_published_commit(self):
        # The push reached origin, but the reply never updated origin/main in this checkout.
        sha = self.commit_without_publishing()
        self.git(self.base, 'clone', self.root, self.base/'other')
        self.git(self.base/'other', 'push', self.remote, sha + ':refs/heads/main')
        code, events = self.run_worker(mode='discard')
        self.assertEqual(code, 0, events)
        self.assertIsNone(events[-1]['message'])
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), sha)

    def advance_remote(self, name='shaders/beta/body.metal', text='UPSTREAM\n'):
        upstream = self.base/'upstream'
        if not upstream.exists():
            self.git(self.base, 'clone', '-b', 'main', self.remote, upstream)
        (upstream/name).write_text(text)
        self.git(upstream, '-c', 'user.name=Upstream', '-c', 'user.email=upstream@example.invalid', 'commit', '-am', 'Advance main')
        self.git(upstream, 'push', 'origin', 'main')

    def test_checkout_behind_main_stops_before_codex(self):
        self.advance_remote()
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertFalse(events[-1]['recoveryRequired'])
        self.assertIn('missing commits from origin/main', events[-1]['message'])
        self.assertFalse((self.job/'invocations.jsonl').exists())
        self.assertFalse((self.root/'.git/holodeck-request-owner.json').exists())
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), self.base_sha)

    def test_saved_candidate_resumes_after_the_checkout_catches_up(self):
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'prepare_publication', side_effect=worker_module.CleanupError('Interrupted preparation')):
            self.assertTrue(self.worker_failure(worker)['recoveryRequired'])
        self.advance_remote()
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertTrue(events[-1]['recoveryRequired'])
        self.assertIn('missing commits from origin/main', events[-1]['message'])
        self.assertIn(b'+EDIT', worker.read_candidate_checkpoint()[0])

        self.git(self.root, 'pull', '--ff-only', 'origin', 'main')
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual((self.job/'implementation-count').read_text(), '1')
        self.assertEqual(self.git(self.remote, 'show', 'main:shaders/beta/body.metal'), 'UPSTREAM\n')
        self.assertEqual(self.git(self.remote, 'show', 'main:shaders/alpha/body.metal'), 'EDIT\n')

    def test_changed_checkout_error_names_the_branch_and_commit_to_restore(self):
        worker = self.ignored_worker()
        base = self.git(self.root, 'rev-parse', 'HEAD').strip()
        worker.save(headRef='refs/heads/main')
        self.git(self.root, 'checkout', '-b', 'authoring')
        self.git(self.root, 'commit', '--allow-empty', '-m', 'Newer work')
        head = self.git(self.root, 'rev-parse', 'HEAD').strip()
        with self.assertRaises(worker_module.CleanupError) as changed:
            worker.check_candidate_head()
        self.assertIn(f'Recovery needs branch main at {base}, but the checkout is on branch authoring at {head}.', str(changed.exception))
        self.git(self.root, 'checkout', '--detach')
        with self.assertRaisesRegex(worker_module.CleanupError, 'needs branch main, but the checkout is on a detached HEAD at ' + head):
            worker.check_checkout_head('HEAD')

    def test_unchanged_request_completes_on_an_unpublished_commit(self):
        self.git(self.root, 'commit', '--allow-empty', '-m', 'Unpublished')
        head = self.git(self.root, 'rev-parse', 'HEAD').strip()
        self.request['prompt'] = 'unchanged'
        self.save_request()
        # Each delivery to the TV replays the saved result.
        for attempt in ('first run', 'replay'):
            with self.subTest(attempt=attempt):
                code, events = self.run_worker()
                self.assertEqual(code, 0, events)
                self.assertFalse(self.result(events)['changed'])
                self.assertEqual(self.result(events)['commitSHA'], head)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.base_sha)

    def test_unchanged_replay_survives_an_amended_commit_even_offline(self):
        (self.root/'shaders/beta/body.metal').write_text('NEWER\n')
        self.git(self.root, 'commit', '-am', 'Local shader')
        self.request['prompt'] = 'unchanged'
        self.save_request()
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        result = self.result(events)
        self.git(self.root, 'commit', '--amend', '-m', 'Reworded')
        self.assertNotEqual(self.git(self.root, 'rev-parse', 'HEAD').strip(), result['commitSHA'])
        self.git(self.root, 'remote', 'set-url', 'origin', self.base/'unreachable')
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events), result)
        self.assertIn('preparePublication', [e['event'] for e in events])

    def test_unchanged_repair_on_an_unpublished_commit_keeps_the_published_result(self):
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        published = self.result(events)['commitSHA']
        self.git(self.root, 'commit', '--allow-empty', '-m', 'Unpublished')
        worker_module.write(self.job/'repair.json', {'attemptID': str(uuid.uuid4()), 'shaderID': 'alpha', 'diagnostic': 'Retry'})
        for attempt in ('repair', 'replay'):
            with self.subTest(attempt=attempt):
                code, events = self.run_worker()
                self.assertEqual(code, 0, events)
                self.assertTrue(self.result(events)['changed'])
                self.assertEqual(self.result(events)['commitSHA'], published)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), published)

    def test_redelivery_uses_the_current_library_after_newer_edits_or_removal(self):
        self.request['prompt'] = 'new'
        self.save_request()
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        result = self.result(events)
        calls = len(self.invocations())

        def edit_shader():
            (self.root/'shaders/gamma/body.metal').write_text('NEWER\n')

        def edit_helper():
            (self.root/'shared/common.metal').write_text('NEWER HELPER\n')

        def remove_shader():
            shutil.rmtree(self.root/'shaders/gamma')
            index = json.loads((self.root/'index.json').read_text())
            index['shaders'].remove('gamma')
            (self.root/'index.json').write_text(json.dumps(index))

        for change in (edit_shader, edit_helper, remove_shader):
            with self.subTest(change=change.__name__):
                change()
                self.git(self.root, 'add', '--all')
                self.git(self.root, 'commit', '-m', change.__name__)
                head = self.git(self.root, 'rev-parse', 'HEAD')
                code, events = self.run_worker()
                self.assertEqual(code, 0, events)
                self.assertEqual(self.result(events), result)
                self.assertTrue(any(event['event'] == 'preparePublication' for event in events))
                self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD'), head)
        self.assertEqual(len(self.invocations()), calls)

    def test_redelivery_from_an_older_branch_waits_for_recovery(self):
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        result = self.result(events)
        self.git(self.root, 'checkout', '-b', 'older', self.base_sha)
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertTrue(events[-1]['recoveryRequired'])
        self.assertIn(f"does not include the published commit {result['commitSHA']}", events[-1]['message'])
        self.git(self.root, 'merge', '--ff-only', 'origin/main')
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events), result)

    def test_confirmed_push_rejection_finishes_parking_after_interruption(self):
        worker = worker_module.Worker(self.config, self.job)
        run_git = worker.git

        def git(*args, **kwargs):
            if args[:2] == ('push', 'origin'):
                return subprocess.CompletedProcess(args, 1, stdout='!\tHEAD:refs/heads/main\t[remote rejected] (protected branch)', stderr='')
            return run_git(*args, **kwargs)

        with patch.object(worker, 'git', side_effect=git), patch.object(worker, 'prepare_publication'), \
                patch.object(worker, 'finish_retained_failure', side_effect=worker_module.CleanupError('Interrupted parking')):
            failure = self.worker_failure(worker)
        self.assertTrue(failure['recoveryRequired'])
        self.assertTrue(worker.owner.exists())
        self.assertIn('protected branch', worker.checkpoint['retainedFailure']['diagnostic'])
        restarted = worker_module.Worker(self.config, self.job)
        saved = (self.job/'checkpoint.json').read_bytes()
        candidate = restarted.read_candidate_checkpoint()
        with patch.object(restarted, 'confirm_publication',
                          side_effect=worker_module.CleanupError('Cannot confirm publication')):
            unconfirmed = self.worker_failure(restarted)
        self.assertTrue(unconfirmed['recoveryRequired'])
        self.assertIn('Cannot confirm publication', unconfirmed['message'])
        self.assertEqual((self.job/'checkpoint.json').read_bytes(), saved)
        self.assertEqual(restarted.read_candidate_checkpoint(), candidate)
        self.assertTrue(restarted.owner.exists())
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'requestFailedWithFilesRetained')
        self.assertFalse(worker.owner.exists())
        self.assertIn(b'+EDIT', worker.read_candidate_checkpoint()[0])
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), '')
        self.assertEqual(len(self.invocations()), 2)

        self.job = self.base/'next-request'
        self.job.mkdir()
        self.request.update(id=str(uuid.uuid4()), prompt='named')
        self.save_request()
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)

    def test_late_publication_is_adopted_before_parking(self):
        self.assert_late_publication_adopted(parked=False)

    def test_late_publication_is_adopted_after_parking_and_result_write(self):
        self.assert_late_publication_adopted(parked=True)

    def seed_late_publication(self, *, parked):
        worker = self.ignored_worker()
        (self.root/'shaders/alpha/body.metal').write_bytes(b'VERIFIED\n')
        worker.save_patch()
        manifest = worker.candidate_manifest()
        self.git(self.root, 'commit', '-am', 'Verified candidate')
        sha = self.git(self.root, 'rev-parse', 'HEAD').strip()
        outcome = dict(outputKind='edited', shaderID='alpha', changed=True, summary='Verified', approximations=[])
        worker.save(attemptID='initial', outcome=outcome, commitSHA=sha, commitManifest=manifest,
                    retainedFailure=dict(attemptID='initial', diagnostic='Earlier push did not publish', unpublishedSHA=sha))
        if parked:
            with self.assertRaises(worker_module.RetainedRequestFailure):
                worker.finish_retained_failure(worker.checkpoint['retainedFailure'])
            self.assertIsNone(worker.checkpoint['commitSHA'])
        self.git(self.root, 'push', 'origin', sha + ':main')
        return worker, sha

    def assert_late_publication_adopted(self, *, parked):
        _, sha = self.seed_late_publication(parked=parked)
        restarted = worker_module.Worker(self.config, self.job)
        if parked:
            # The result can become durable before the failure intent is cleared.
            with patch.object(restarted, 'retire_published_candidate', side_effect=OSError('Interrupted retirement')), \
                    patch.object(restarted, 'prepare_publication'):
                failure = self.worker_failure(restarted)
            self.assertTrue(failure['recoveryRequired'])
            self.assertEqual(restarted.previous_publication()['commitSHA'], sha)

        wrapper = self.base/'forbid-replay-push'
        wrapper.write_text(f"#!{sys.executable}\nimport os, sys\n"
                           f"assert 'push' not in sys.argv\nos.execv({self.config['git']!r}, sys.argv)\n")
        wrapper.chmod(0o755)
        self.config['git'] = str(wrapper)
        worker_module.write(self.config_path, self.config)
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        self.assertEqual(self.result(events)['commitSHA'], sha)
        self.assertFalse((self.job/'invocations.jsonl').exists())
        self.assertIsNone(json.loads((self.job/'checkpoint.json').read_bytes())['retainedFailure'])
        self.assertFalse(restarted.owner.exists())
        self.assertEqual(self.git(self.root, 'show', 'origin/main:shaders/alpha/body.metal'), 'VERIFIED\n')

    def test_late_publication_without_manifest_finishes_parked_failure(self):
        self.assert_manifestless_late_publication_retained(parked=True)

    def test_late_publication_without_manifest_releases_unchanged_owner(self):
        self.assert_manifestless_late_publication_retained(parked=False)

    def test_late_publication_without_manifest_retains_dirty_owner_and_edits(self):
        self.assert_manifestless_late_publication_retained(parked=False, dirty=True)

    def test_late_publication_without_manifest_resumes_durable_parking(self):
        self.assert_manifestless_late_publication_retained(parked=False, parking=True)

    def test_late_publication_without_manifest_releases_converted_nonpublication_files(self):
        self.configure_manifestless_filters()
        self.assert_manifestless_late_publication_retained(parked=False)
        self.assertEqual((self.root/'notes.txt').read_bytes(), b'notes\r\n')
        self.assertEqual((self.root/'filtered.txt').read_bytes(), b'expanded\n')

    def test_late_publication_without_manifest_preserves_edits_hidden_by_clean_filter(self):
        self.configure_manifestless_filters()
        self.assert_manifestless_late_publication_retained(
            parked=False, blocked_path='filtered.txt', local_edit=b'expanded  \n')

    def test_late_publication_without_manifest_preserves_converted_shader_source(self):
        self.configure_manifestless_filters(converted_source=True)
        self.assert_manifestless_late_publication_retained(parked=False, blocked_path='shaders/beta/body.metal')

    def configure_manifestless_filters(self, *, converted_source=False):
        clean = self.base/'clean filter.py'
        clean.write_text('import sys\nprint(sys.stdin.read().strip().replace("expanded", "pointer"))\n')
        smudge = self.base/'smudge filter.py'
        smudge.write_text('import sys\nsys.stdout.write(sys.stdin.read().replace("pointer", "expanded"))\n')
        for direction, script in (('clean', clean), ('smudge', smudge)):
            command = shlex.join([sys.executable, str(script)])
            self.git(self.root, 'config', f'filter.fixture.{direction}', command)
        self.git(self.root, 'config', 'filter.fixture.required', 'true')
        attrs = 'notes.txt text eol=crlf\nfiltered.txt filter=fixture\n'
        names = ['notes.txt', 'filtered.txt']
        if converted_source:
            names.append('shaders/beta/body.metal')
            attrs += 'shaders/beta/body.metal text eol=crlf\n'
        (self.root/'.gitattributes').write_text(attrs)
        (self.root/'notes.txt').write_bytes(b'notes\n')
        (self.root/'filtered.txt').write_bytes(b'pointer\n')
        self.git(self.root, 'add', '.gitattributes', *names)
        self.git(self.root, 'commit', '-m', 'Configure checkout conversion')
        for name in names:
            (self.root/name).unlink()
        self.git(self.root, 'checkout', '--', *names)
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), '')

    def assert_manifestless_late_publication_retained(self, *, parked, dirty=False, parking=False,
                                                     blocked_path=None, local_edit=None):
        worker, sha = self.seed_late_publication(parked=parked)
        worker.save(commitManifest=None)
        if dirty:
            blocked_path = 'shaders/alpha/body.metal'
            local_edit = b'Temporary edits\n'
        if local_edit is not None:
            self.git(self.root, 'update-index', '--assume-unchanged', blocked_path)
            (self.root/blocked_path).write_bytes(local_edit)
            if not dirty:
                self.assertEqual(self.git(self.root, 'hash-object', '--path=' + blocked_path, blocked_path),
                                 self.git(self.root, 'rev-parse', 'HEAD:' + blocked_path))
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), '')
        blocked_bytes = (self.root/blocked_path).read_bytes() if blocked_path else None
        if parking:
            worker.mark_checkout(parked=True)
        candidate = (self.job/'candidate-checkpoint.json').read_bytes()
        head = self.git(self.root, 'rev-parse', 'HEAD')
        for _ in range(2):
            worker = worker_module.Worker(self.config, self.job)
            git = worker.git

            def checked_git(*args, **kwargs):
                self.assertNotIn(args[0], ('push', 'checkout'))
                if not parking:
                    self.assertNotEqual(args[0], 'reset')
                return git(*args, **kwargs)

            with patch.object(worker, 'git', side_effect=checked_git), \
                    patch.object(worker, 'codex', side_effect=AssertionError('Unexpected Codex call')), \
                    patch.object(worker, 'prepare_publication', side_effect=AssertionError('Unexpected adoption')):
                failure = self.worker_failure(worker)
            self.assertEqual(failure['recoveryRequired'], blocked_path is not None)
            self.assertEqual(worker.owner.exists(), blocked_path is not None)
            if blocked_path:
                self.assertIn(blocked_path + ' differs', failure['message'])
                self.assertEqual((self.root/blocked_path).read_bytes(), blocked_bytes)
            else:
                self.assertEqual(failure['failureKind'], 'requestFailedWithFilesRetained')
                self.assertIn(f'Commit {sha} reached main', failure['message'])
                self.assertIsNone(worker.checkpoint['commitSHA'])
            if not parking:
                self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD'), head)
            self.assertEqual((self.job/'candidate-checkpoint.json').read_bytes(), candidate)
            self.assertFalse((self.job/'worker-result.json').exists())
            self.assertEqual(self.git(self.root, 'rev-parse', 'origin/main').strip(), sha)

    def test_completed_publication_sha_does_not_force_recovery_on_redelivery(self):
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        original = self.result(events)
        checkpoint = self.job/'checkpoint.json'
        saved = json.loads(checkpoint.read_bytes())
        self.assertIsNone(saved['commitSHA'])
        (self.root/'shaders/beta/metadata.json').write_text('{"id":"beta"}')
        self.git(self.root, 'commit', '-am', 'Invalid metadata')
        for attempt in ('initial', None):
            with self.subTest(attempt=attempt):
                worker_module.write(checkpoint, {**saved, 'attemptID': attempt, 'commitSHA': original['commitSHA']})
                code, events = self.run_worker()
                self.assertEqual(code, 1, events)
                self.assertFalse(events[-1]['recoveryRequired'])
                self.assertIn('shared declaration', events[-1]['message'])

    def test_redelivery_preserves_external_edits_and_reports_a_missing_publication(self):
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        result = (self.job/'worker-result.json').read_bytes()
        source = self.root/'shaders/beta/body.metal'
        original = source.read_bytes()
        source.write_bytes(b'External edits\n')
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertTrue(events[-1]['recoveryRequired'])
        self.assertIn('Commit or stash', events[-1]['message'])
        self.assertEqual(source.read_bytes(), b'External edits\n')
        source.write_bytes(original)

        self.git(self.remote, 'update-ref', 'refs/heads/main', self.base_sha)
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertFalse(events[-1]['recoveryRequired'])
        self.assertIn('no longer on main', events[-1]['message'])
        self.assertEqual((self.job/'worker-result.json').read_bytes(), result)
        self.assertEqual(len(self.invocations()), 2)

    def test_partial_completion_preserves_restore_protection_for_upstream_id(self):
        previous = {'status': 'completed', 'outputKind': 'new', 'shaderID': 'gamma',
                    'changed': True, 'summary': 'Earlier candidate', 'approximations': []}
        self.assert_new_candidate_collision_protected({'status': 'completed', 'outputKind': 'new'}, previous=previous)

    def test_malformed_first_reply_protects_independent_upstream_addition(self):
        self.assert_new_candidate_collision_protected([])

    def test_scope_rejected_staged_candidate_protects_identical_upstream_after_restart(self):
        reply = {'status': 'completed', 'outputKind': 'new', 'shaderID': 'gamma',
                 'changed': True, 'summary': 'New candidate', 'approximations': []}
        self.assert_new_candidate_collision_protected(reply, staged=True, identical=True, interrupt=True)

    def test_parked_legacy_additions_recover_provenance_before_rebase(self):
        self.assert_new_candidate_collision_protected([], staged=True, legacy=True)

    def test_identical_legacy_body_only_addition_retains_its_bytes(self):
        worker = self.ignored_worker()
        shader = self.root/'shaders/gamma'
        shader.mkdir()
        name = 'shaders/gamma/body.metal'
        (self.root/name).write_bytes(b'GAMMA\n')
        worker.save_patch()
        snapshot = worker.candidate_checkpoint_record()
        snapshot.pop('base')
        snapshot.pop('newShaderIDs')
        worker.write_candidate_checkpoint(snapshot)

        (shader/'metadata.json').write_text('{"id":"gamma"}')
        self.git(self.root, 'add', 'shaders/gamma')
        self.git(self.root, 'commit', '-m', 'Upstream now owns gamma')
        worker.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip())
        worker.capture_legacy_candidate_ids()
        self.assertTrue(worker.restore_patch())
        conflicts = worker.restore_conflicts(None)
        conflict = conflicts['shaders/gamma/metadata.json']
        self.assertEqual(conflict['retainedShaderID'], 'gamma')
        evidence = json.loads(Path(conflict['evidenceFile']).read_bytes())
        self.assertEqual(base64.b64decode(evidence['untracked'][name]['data']), b'GAMMA\n')
        reply = dict(outputKind='edited', resolvedRestoreConflicts=list(conflicts))
        with self.assertRaisesRegex(worker_module.CandidateError, 'Preserve the upstream shader'):
            worker.accept_restore_resolution({**reply, 'shaderID': 'gamma'}, conflicts)
        worker.accept_restore_resolution({**reply, 'shaderID': 'alpha'}, conflicts)

    def test_advanced_legacy_base_recovers_additions_and_outcome_for_other_conflicts(self):
        worker = self.ignored_worker()
        shader = self.root/'shaders/gamma'
        shader.mkdir()
        (shader/'body.metal').write_bytes(b'GAMMA\n')
        (shader/'metadata.json').write_text('{"id":"gamma"}')
        self.git(self.root, 'add', 'shaders/gamma')
        worker.save_patch()
        snapshot = worker.candidate_checkpoint_record()
        snapshot.pop('base')
        snapshot.pop('newShaderIDs')
        worker.write_candidate_checkpoint(snapshot)
        self.git(self.root, 'commit', '-m', 'Upstream now owns gamma')
        worker.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip(),
                    outcome={'status': 'completed', 'outputKind': 'new', 'shaderID': 'beta'})

        worker.capture_legacy_candidate_ids()
        saved, _, ids = worker.read_candidate_checkpoint()
        self.assertEqual(ids, ['gamma'])
        beta_path = 'shaders/beta/body.metal'
        worker.record_restore_conflicts({beta_path: {'diagnostic': 'Existing upstream path'}}, saved, ids, legacy=True)
        conflicts = worker.restore_conflicts(None)
        self.assertEqual(conflicts[beta_path]['retainedShaderID'], 'beta')
        self.assertEqual(conflicts['shaders/gamma/metadata.json']['retainedShaderID'], 'gamma')
        outcome = {'outputKind': 'edited', 'shaderID': 'alpha', 'resolvedRestoreConflicts': list(conflicts)}
        worker.accept_restore_resolution(outcome, conflicts)
        (shader/'body.metal').write_bytes(b'CHANGED\n')
        with self.assertRaisesRegex(worker_module.CandidateError, 'Preserve the upstream shader file'):
            worker.accept_restore_resolution(outcome, conflicts)

    def assert_new_candidate_collision_protected(self, reply, *, previous=None, staged=False,
                                                identical=False, interrupt=False, legacy=False):
        worker = worker_module.Worker(self.config, self.job)
        if previous:
            worker.save(outcome=previous)
        upstream = self.base/'upstream'
        self.git(self.base, 'clone', '-b', 'main', self.remote, upstream)
        self.git(upstream, 'config', 'user.name', 'Request Tests')
        self.git(upstream, 'config', 'user.email', 'request-tests@example.invalid')

        def add_gamma(checkout, contents):
            shader = checkout/'shaders/gamma'
            shader.mkdir()
            (shader/'body.metal').write_bytes(contents)
            (shader/'metadata.json').write_text(json.dumps({'id': 'gamma', 'shared': ['common', 'fragment']}))
            index = checkout/'index.json'
            payload = json.loads(index.read_text())
            payload['shaders'].append('gamma')
            index.write_text(json.dumps(payload))

        add_gamma(upstream, b'UPSTREAM\n')
        self.git(upstream, 'add', '--all')
        self.git(upstream, 'commit', '-m', 'Upstream adds gamma')

        def codex(prompt, *_args, **_kwargs):
            context = json.loads('{' + prompt.split('\n{', 1)[1])
            self.assertEqual(context['previousOutput'], previous)
            if not context['restoreConflicts']:
                add_gamma(self.root, b'UPSTREAM\n' if identical else b'CANDIDATE\n')
                if staged:
                    self.git(self.root, 'add', '--all')
                self.git(upstream, 'push', 'origin', 'main')
                return reply
            conflicts = worker.restore_conflicts(None)
            self.assertEqual({entry['retainedShaderID'] for entry in conflicts.values()
                              if 'retainedShaderID' in entry}, {'gamma'})
            edited = {'shaderID': 'gamma', 'outputKind': 'edited', 'resolvedRestoreConflicts': list(conflicts)}
            with self.assertRaisesRegex(worker_module.CandidateError, 'Preserve the upstream shader'):
                worker.accept_restore_resolution(edited, conflicts)
            self.assertEqual(self.git(self.root, 'show', 'origin/main:shaders/gamma/body.metal'), 'UPSTREAM\n')
            if not staged or identical:
                self.assertEqual((self.root/'shaders/gamma/body.metal').read_bytes(), b'UPSTREAM\n')
            raise worker_module.WorkerInterrupted(15)

        save_patch = worker.save_patch

        def park_candidate():
            save_patch()
            worker.park_checkpoint()
            if legacy:
                snapshot = worker.candidate_checkpoint_record()
                snapshot.pop('newShaderIDs')
                snapshot.pop('base')
                worker.write_candidate_checkpoint(snapshot)
            raise worker_module.WorkerInterrupted(15)

        with patch.object(worker, 'save_patch', side_effect=park_candidate), \
                patch.object(worker, 'codex', side_effect=codex), contextlib.redirect_stdout(io.StringIO()), \
                self.assertRaises(worker_module.WorkerInterrupted):
            worker.perform()

        self.git(self.root, 'pull', '--ff-only', 'origin', 'main')
        worker = worker_module.Worker(self.config, self.job)
        if interrupt:
            with patch.object(worker, 'restore_owned_patch', side_effect=worker_module.WorkerInterrupted(15)), \
                    contextlib.redirect_stdout(io.StringIO()), self.assertRaises(worker_module.WorkerInterrupted):
                worker.perform()
            self.assertEqual(worker.read_candidate_checkpoint()[2], ['gamma'])
            self.assertFalse(worker.restore_conflicts(None))
            worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'codex', side_effect=codex), contextlib.redirect_stdout(io.StringIO()), \
                self.assertRaises(worker_module.WorkerInterrupted):
            worker.perform()
        self.assertTrue(worker.restore_conflicts(None))

    def test_compilation_failure_repairs_and_keeps_attempt_evidence(self):
        self.request['prompt']='repair';self.save_request();code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertTrue(any(e.get('stage')=='repairing' for e in events))
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_text(),'EDIT\n')
        self.assertEqual((self.job/'implementation-count').read_text(),'2')
        repair = self.repair_context()
        self.assertEqual(repair['phase'], 'compile')
        self.assertIn('+BAD', repair['candidateDiff'])

    def test_scope_failure_gets_repair_context_and_keeps_forbidden_content_out_of_prompt(self):
        self.codex.write_text(CODEX.replace(
            "    if status=='completed':",
            f"""    extra = Path('tools/library.py')
    if count == 1: extra.write_text('out of scope content')
    else: extra.write_text({LIBRARY!r})
    if status=='completed':"""
        ))
        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        repair = self.repair_context()
        self.assertEqual(repair['phase'], 'scope')
        self.assertEqual(repair['diagnostic'], 'Forbidden change: tools/library.py')
        self.assertIn('tools/library.py', repair['changedPaths'])
        self.assertNotIn('tools/library.py', repair['candidateDiff'])
        self.assertEqual((self.root/'tools/library.py').read_text(), LIBRARY)

    def test_gpu_repair_runs_gpu_first_and_completes_compilation_once(self):
        self.trace_tool(TOOL.replace("if any('BAD'", "if '--gpu-only' in args and any('BAD'"))
        self.request['prompt'] = 'repair'
        self.save_request()

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual(self.repair_context()['phase'], 'gpu')
        self.assertEqual([check['phase'] for check in self.check_trace() if check['body'] == 'EDIT'],
                         ['gpu', 'compile'])

    def test_render_repair_reruns_the_failed_sample_then_reuses_it_for_review(self):
        tool = TOOL.replace("if any('BAD'", "if False and any('BAD'").replace(
            "Path(sys.argv[3]).write_bytes",
            """if '/after/' in args[2] and args[-1] == '3' and 'BAD' in Path(args[1]).read_text():
    print('Fixture render diagnostic', file=sys.stderr)
    raise SystemExit(1)
Path(sys.argv[3]).write_bytes"""
        )
        self.trace_tool(tool)
        self.request['prompt'] = 'repair'
        self.save_request()

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        repair = self.repair_context()
        self.assertEqual((repair['phase'], repair['shaderID'], repair['sampleTime']), ('render', 'alpha', 3))
        self.assertIn('Fixture render diagnostic', repair['diagnostic'])
        checks = self.check_trace()
        recovered = [check for check in checks if 'EDIT' in check['body']]
        self.assertEqual([(check['phase'], check.get('time')) for check in recovered],
                         [('render', 3), ('compile', None), ('gpu', None), ('render', 0), ('render', 10)])
        self.assertIn({'phase': 'render', 'body': 'COMMON\nALPHA\nFRAGMENT\n',
                       'variant': 'alpha', 'time': 3}, checks)

    def parked_gpu_repair(self):
        worker = worker_module.Worker(self.config, self.job)
        worker.request = self.request
        worker.save(base=self.base_sha, attemptID='initial', threadID='00000000-0000-0000-0000-000000000042')
        worker_module.write(worker.owner, {'id': self.request['id'], 'directory': str(self.job)})
        (self.root/'shaders/alpha/body.metal').write_text('BAD\n')
        worker.save(verificationRepair={
            'attemptID': 'initial', 'base': self.base_sha, 'phase': 'gpu',
            'diagnostic': 'Fails GPU check', 'shaderID': 'alpha', 'sampleTime': None, 'restoreConflict': False,
        })
        worker.park()
        # Simulate interruption while synchronize() owns a clean checkout and validates the baseline.
        worker_module.write(worker.owner, {'id': self.request['id'], 'directory': str(self.job), 'checkpointParked': True})
        self.codex.write_text(CODEX.replace("    elif changed:", """    elif changed:
        assert Path('shaders/alpha/body.metal').read_text() == 'BAD\\n'"""))
        self.trace_tool()

    def test_resumes_checkpointed_repair_after_interrupted_baseline_validation(self):
        self.parked_gpu_repair()

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        repair = self.repair_context()
        self.assertFalse(repair['baseAdvanced'])
        self.assertIn('+BAD', repair['candidateDiff'])
        self.assertEqual(repair['diagnostic'], 'Fails GPU check')
        self.assertEqual([check['phase'] for check in self.check_trace() if check['body'] == 'EDIT'],
                         ['gpu', 'compile'])
        self.assertIsNone(json.loads((self.job/'checkpoint.json').read_text())['verificationRepair'])

    def test_advanced_base_uses_full_validation_in_normal_order(self):
        self.parked_gpu_repair()
        upstream = self.base/'upstream'
        self.git(self.base, 'clone', '-b', 'main', self.remote, upstream)
        (upstream/'shaders/beta/body.metal').write_text('INTERVENING\n')
        self.git(upstream, '-c', 'user.name=Upstream', '-c', 'user.email=upstream@example.invalid', 'commit', '-am', 'Advance main')
        self.git(upstream, 'push', 'origin', 'main')
        # The user updates their checkout after the candidate has been parked.
        (self.root/'.git/holodeck-request-owner.json').unlink()
        self.git(self.root, 'pull', '--ff-only', 'origin', 'main')

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertTrue(self.repair_context()['baseAdvanced'])
        self.assertEqual([check['phase'] for check in self.check_trace() if check['body'] == 'EDIT'],
                         ['compile', 'gpu'])
        self.assertEqual((self.root/'shaders/beta/body.metal').read_text(), 'INTERVENING\n')

    def test_interruption_during_candidate_baseline_probe_saves_new_failure(self):
        worker = self.ignored_worker()
        worker.save(attemptID='initial', outcome={'shaderID': 'alpha'}, verificationRepair={'diagnostic': 'old'})
        candidate = self.root/'shaders/alpha/body.metal'
        candidate.write_text('BAD\n')
        failure = worker_module.VerificationError('new GPU failure', command=['unused'], phase='gpu')
        with patch.object(worker, 'probe_candidate_failure', side_effect=worker_module.WorkerInterrupted(15)):
            with self.assertRaises(worker_module.WorkerInterrupted):
                worker.remember_verification_failure(failure, {'shaderID': 'alpha'}, 'verification')
        saved = json.loads((self.job/'checkpoint.json').read_text())['verificationRepair']
        self.assertTrue(saved['pending'])
        self.assertEqual(saved['diagnostic'], 'new GPU failure')
        self.assertEqual(candidate.read_text(), 'ALPHA\n')
        with contextlib.redirect_stdout(io.StringIO()):
            restarted = worker_module.Worker(self.config, self.job)
            restarted.request = self.request
            restarted.synchronize()
        self.assertFalse(restarted.checkpoint['verificationRepair']['pending'])
        self.assertEqual(candidate.read_text(), 'BAD\n')

    def test_verified_repair_resumes_publication_without_another_writable_call(self):
        self.request['prompt'] = 'repair'
        self.save_request()
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker, 'prepare_publication', side_effect=worker_module.WorkerInterrupted(15)):
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(worker_module.WorkerInterrupted):
                worker.perform()
        saved = json.loads((self.job/'checkpoint.json').read_text())
        self.assertIsNone(saved['verificationRepair'])
        self.assertEqual(saved['verifiedCandidate']['base'], self.base_sha)
        saved['verifiedCandidate'].pop('fingerprintVersion')
        saved['verifiedCandidate']['fingerprint'] = 'legacy-fingerprint'
        worker_module.write(self.job/'checkpoint.json', saved)

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual((self.job/'implementation-count').read_text(), '2')
        self.assertEqual(self.git(self.root,'show','HEAD:shaders/alpha/body.metal'), 'EDIT\n')

    def test_verified_executable_addition_resumes_with_the_same_fingerprint(self):
        self.request['prompt'] = 'new'
        self.save_request()
        self.git(self.root, 'config', 'core.filemode', 'true')
        self.git(self.root, 'config', 'apply.whitespace', 'error')
        self.codex.write_text(CODEX.replace(
            "        Path('shaders/gamma/body.metal').write_text('NEW\\n')",
            "        assert count == 1\n"
            "        Path('shaders/gamma/body.metal').write_text('NEW   \\n')\n"
            "        Path('shaders/gamma/body.metal').chmod(0o755)"))
        worker = worker_module.Worker(self.config, self.job)
        stage = worker.stage_candidate

        def interrupt_after_staging(manifest):
            stage(manifest)
            raise worker_module.WorkerInterrupted(15)

        with patch.object(worker, 'prepare_publication'), \
                patch.object(worker, 'stage_candidate', side_effect=interrupt_after_staging), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(worker_module.WorkerInterrupted):
            worker.perform()
        checkpoint = json.loads((self.job/worker_module.CANDIDATE_CHECKPOINT).read_text())
        body = 'shaders/gamma/body.metal'
        self.assertEqual(checkpoint['untracked'][body]['mode'], '100755')
        verified = worker.checkpoint['verifiedCandidate']['fingerprint']
        self.assertEqual(worker.fingerprint(), verified)
        self.assertIn(body, self.git(self.root, 'diff', '--cached', '--name-only').splitlines())

        resumed = worker_module.Worker(self.config, self.job)
        verify = resumed.verify_candidate
        observed = []

        def verify_restored(outcome, repair):
            observed.append(resumed.fingerprint())
            return verify(outcome, repair)

        with patch.object(resumed, 'verify_candidate', side_effect=verify_restored), \
                patch.object(resumed, 'prepare_publication'), contextlib.redirect_stdout(io.StringIO()):
            resumed.perform()

        self.assertEqual(observed, [verified])
        self.assertEqual((self.job/'implementation-count').read_text(), '1')
        self.assertEqual(self.git(self.root, 'ls-tree', 'origin/main', '--', body).split()[0], '100755')
        self.assertEqual(self.git(self.root, 'show', f'origin/main:{body}'), 'NEW   \n')

    def test_restore_reports_a_mode_only_collision_and_accepts_byte_only_checkpoints(self):
        worker = self.ignored_worker()
        name = 'shaders/gamma/body.metal'
        body = self.root/name
        body.parent.mkdir()
        body.write_bytes(b'SAME\n')
        body.chmod(0o755)
        worker.park()
        body.parent.mkdir(exist_ok=True)
        body.write_bytes(b'SAME\n')
        body.chmod(0o644)
        self.git(self.root, 'add', '--', name)
        self.git(self.root, 'commit', '-m', 'Upstream added non-executable body')
        worker.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip())

        with contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(worker.restore_patch())
        conflict_path = self.job/'restore-conflicts.json'
        active = json.loads(conflict_path.read_text())
        evidence = json.loads(Path(active[name]['evidenceFile']).read_text())['files'][name]
        self.assertEqual(base64.b64decode(evidence['candidate']), b'SAME\n')
        self.assertEqual(evidence['candidateMode'], '100755')
        self.assertEqual(worker.workspace_record(name)['mode'], '100644')

        conflict_path.unlink()
        self.git(self.root, 'config', 'core.filemode', 'false')
        disabled = worker_module.Worker(self.config, self.job)
        disabled.request = self.request
        self.assertFalse(disabled.restore_patch())
        body.unlink()
        self.assertFalse(disabled.restore_patch())
        self.assertEqual(disabled.workspace_record(name)['mode'], '100644')
        self.assertFalse(conflict_path.exists())

        # Older records matched existing files using only the saved bytes.
        journal = self.job/worker_module.CANDIDATE_CHECKPOINT
        old_snapshot = {'patch': '', 'untracked': {name: evidence['candidate']}}
        worker_module.write(journal, old_snapshot)
        self.assertFalse(worker.restore_patch())
        self.assertFalse(conflict_path.exists())
        body.unlink()
        self.assertFalse(worker.restore_patch())
        self.assertEqual(worker.read_workspace_with_mode(name, limit=None), (b'SAME\n', '100644'))

    def test_filemode_disabled_normalizes_new_and_tracked_index_modes(self):
        worker = self.ignored_worker()
        tracked = 'shaders/alpha/body.metal'
        added = 'shaders/gamma/body.metal'
        (self.root/added).parent.mkdir()
        for name in (tracked, added):
            (self.root/name).write_text('CANDIDATE\n')
            (self.root/name).chmod(0o755)
        self.git(self.root, 'config', 'core.filemode', 'true')
        self.git(self.root, 'add', '--', tracked, added)
        self.assertTrue(all(line.startswith('100755 ') for line in self.git(self.root, 'ls-files', '-s', tracked, added).splitlines()))
        self.git(self.root, 'config', 'core.filemode', 'false')
        worker = worker_module.Worker(self.config, self.job)
        worker.request = self.request
        manifest = worker.candidate_manifest()
        self.assertEqual([manifest[name]['mode'] for name in (tracked, added)], ['100644', '100644'])
        worker.stage_candidate(manifest)
        self.assertTrue(all(line.startswith('100644 ') for line in self.git(self.root, 'ls-files', '-s', tracked, added).splitlines()))
        self.git(self.root, 'commit', '-m', 'Publish with mode detection disabled')
        worker.verify_commit('HEAD', manifest)

    def test_setup_and_request_accept_unpublished_commits_on_current_branch(self):
        self.git(self.root, 'checkout', '-b', 'authoring')
        self.git(self.root, 'commit', '--allow-empty', '-m', 'Unpublished before setup')
        worker = worker_module.Worker(self.config, self.job)
        with patch.object(worker_module, 'run'), patch.object(worker, 'require_checker'), \
                patch.object(worker, 'codex'), contextlib.redirect_stdout(io.StringIO()):
            worker.preflight()
        self.assertEqual(self.git(self.root, 'branch', '--show-current').strip(), 'authoring')
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.base_sha)
        self.git(self.root, 'commit', '--allow-empty', '-m', 'Unpublished after setup')
        parent = self.git(self.root, 'rev-parse', 'HEAD').strip()

        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        self.assertEqual(self.git(self.root, 'branch', '--show-current').strip(), 'authoring')
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD^').strip(), parent)
        self.assertEqual(self.git(self.root, 'rev-parse', 'main').strip(), self.base_sha)
        self.assertEqual(self.git(self.remote, 'rev-parse', 'main').strip(), self.result(events)['commitSHA'])

    def test_setup_requires_push_access_and_the_latest_main(self):
        def preflight():
            worker = worker_module.Worker(self.config, self.job)
            with patch.object(worker_module, 'run'), patch.object(worker, 'require_checker'), \
                    patch.object(worker, 'codex'), contextlib.redirect_stdout(io.StringIO()):
                worker.preflight()

        self.git(self.root, 'remote', 'set-url', '--push', 'origin', self.base/'unreachable')
        with self.assertRaisesRegex(worker_module.OperationalError, 'git push exited with status 128'):
            preflight()
        self.git(self.root, 'remote', 'set-url', '--push', 'origin', self.remote)
        self.advance_remote()
        with self.assertRaisesRegex(worker_module.OperationalError, 'missing commits from origin/main'):
            preflight()
        self.assertFalse((self.root/'.git/holodeck-checkout-id').exists())
        self.git(self.root, 'pull', '--ff-only', 'origin', 'main')
        preflight()
        self.git(self.root, 'remote', 'set-url', 'origin', self.base/'unreachable')
        with self.assertRaisesRegex(worker_module.OperationalError, 'git fetch exited with status 128'):
            preflight()

    def test_prompt_keeps_failing_shader_ahead_of_unrelated_paths(self):
        worker = self.ignored_worker()
        (self.root/'shaders/alpha/body.metal').write_text('PROMPT_TARGET\n')
        assets = self.root/'assets'; assets.mkdir()
        for i in range(65):
            (assets/f'file-{i}').write_text('forbidden contents')
        context = worker.repair_prompt_context({'base': self.base_sha, 'shaderID': 'alpha'})
        self.assertEqual(context['changedPaths'][0], 'shaders/alpha/body.metal')
        self.assertTrue(context['changedPathsTruncated'])
        self.assertIn('+PROMPT_TARGET', context['candidateDiff'])
        self.assertNotIn('forbidden contents', context['candidateDiff'])

    def test_helper_changes_review_every_affected_shader(self):
        self.request['prompt']='helper';self.save_request();code,events=self.run_worker();self.assertEqual(code,0,events)
        manifests=list((self.job/'evidence').glob('*/manifest.json'));self.assertEqual(len(manifests),1)
        evidence=json.loads(manifests[0].read_text());self.assertEqual({e['shaderID'] for e in evidence},{'alpha','beta'})
        self.assertEqual(len(evidence),12)
        reviews=[i for i in self.invocations() if 'read-only' in i['args']];self.assertEqual(len(reviews),2)
        self.assertTrue(all(i['args'].count('--image')==7 for i in reviews))

    def test_failed_preparation_never_pushes_and_discards_unpublished_work(self):
        code,events=self.run_worker(accept=False);self.assertNotEqual(code,0);self.assertTrue(any(e['event']=='failure' for e in events))
        self.assertEqual(self.git(self.root,'rev-parse','origin/main').strip(),self.base_sha)
        self.assertEqual(self.git(self.root,'status','--porcelain').strip(),'')
        self.assertFalse((self.job/'changes.patch').exists())

    def test_push_race_leaves_both_histories_intact(self):
        upstream = self.base/'upstream'
        self.git(self.base, 'clone', '-b', 'main', self.remote, upstream)
        self.git(self.root, 'checkout', '-b', 'authoring')
        self.git(self.root, 'commit', '--allow-empty', '-m', 'Local ancestor')
        parent = self.git(self.root, 'rev-parse', 'HEAD').strip()

        def race(event):
            if event['event'] == 'preparePublication':
                (upstream/'shaders/beta/body.metal').write_text('INTERVENING\n')
                self.git(upstream, '-c', 'user.name=Upstream', '-c', 'user.email=upstream@example.invalid',
                         'commit', '-am', 'Intervening edit')
                self.git(upstream, 'push', 'origin', 'main')

        code, events = self.run_worker(race)

        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'requestFailedWithFilesRetained')
        self.assertIn('git push exited with status', events[-1]['message'])
        self.assertEqual(self.git(self.root, 'branch', '--show-current').strip(), 'authoring')
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD^').strip(), parent)
        self.assertEqual(self.git(self.root, 'show', 'HEAD:shaders/alpha/body.metal'), 'EDIT\n')
        self.assertEqual(self.git(self.remote, 'show', 'main:shaders/beta/body.metal'), 'INTERVENING\n')
        self.assertEqual((self.job/'implementation-count').read_text(), '1')

    def test_boundary_rejects_other_bodies_logic_and_inconsistent_identity(self):
        worker=worker_module.Worker(self.config,self.job);worker.request=self.request;worker.save(base=self.base_sha)
        outcome={'shaderID':'alpha','outputKind':'edited','changed':True}
        (self.root/'shaders/alpha/body.metal').write_text('EDIT\n')
        (self.root/'shaders/beta/body.metal').write_text('OTHER\n')
        with self.assertRaises(worker_module.CandidateError):worker.scope(outcome)
        self.git(self.root,'reset','--hard',self.base_sha)
        (self.root/'authoring.json').write_text(json.dumps({"schemaVersion":2,"sourceRequirements":{"shaders/alpha/body.metal":["Author"]},"upstreamRequirements":{"source":{"license":"MIT"}},"regressionProfiles":[]}))
        with self.assertRaisesRegex(worker_module.CandidateError,'schema'):worker.scope()
        self.git(self.root,'reset','--hard',self.base_sha)
        with self.assertRaisesRegex(worker_module.CandidateError,'identity'):worker.scope({'shaderID':'alpha','outputKind':'new','changed':True})
        (self.root/'tools/library.py').write_text('pass\n')
        with self.assertRaisesRegex(worker_module.CandidateError,'Forbidden'):worker.scope()

    def test_visual_repair_keeps_failed_frames_and_independent_verdicts(self):
        self.trace_tool()
        self.request['prompt']='visual-repair';self.save_request();code,events=self.run_worker();self.assertEqual(code,0,events)
        messages = [event['message'] for event in events if event['event'] == 'stage']
        self.assertIn('Pass 1 · Writing shader code', messages)
        self.assertEqual([message for message in messages if message.startswith('Pass 2')], [
            'Pass 2 · Fixing a problem found in the visual review',
            'Pass 2 · Compiling the updated library for Mac and Apple TV',
            'Pass 2 · Running GPU tests on the updated library',
            'Pass 2 · Rendering previews of alpha at 0, 3 and 10 seconds',
            'Pass 2 · Checking the appearance and motion of alpha',
            'Pass 2 · Preparing the updated library for Apple TV',
            'Pass 2 · Saving the verified library to Git',
        ])
        paths = sorted((self.job/'evidence').glob('*/alpha/verdict.json'))
        verdicts = [json.loads(path.read_text()) for path in paths]
        self.assertEqual(len(verdicts),2);self.assertEqual([v['passed'] for v in verdicts],[False,True])
        self.assertEqual(len(list((self.job/'evidence').glob('*/alpha/*/*.png'))),12)
        repair = self.repair_context()
        self.assertEqual((repair['phase'], repair['shaderID']), ('review', 'alpha'))
        self.assertEqual([check['phase'] for check in self.check_trace()[-8:]], ['compile', 'gpu'] + ['render'] * 6)

    def test_invalid_visual_evidence_digest_is_operational_without_a_shader_repair(self):
        self.codex.write_text(CODEX.replace("schema['properties']['evidenceDigest']['enum'][0]",
            "'wrong digest ' + str(len((directory/'invocations.jsonl').read_text().splitlines()) - 1)"))

        code, events = self.run_worker()

        self.assertNotEqual(code, 0)
        self.assertEqual((self.job/'implementation-count').read_text(), '1')
        self.assertTrue(any('reviewer returned an invalid verdict' in event.get('message', '') for event in events))
        self.assertEqual(events[-1]['failureKind'], 'requestFailedWithFilesRetained')
        self.assertEqual(sum('read-only' in call['args'] for call in self.invocations()), 2)
        self.assertIn(b'+EDIT', worker_module.Worker(self.config, self.job).read_candidate_checkpoint()[0])
        self.assertEqual(self.git(self.root, 'rev-parse', 'origin/main').strip(), self.base_sha)
        archive = sorted((self.job/'evidence'/'attempt-1'/'alpha').glob('rejected-verdict-*.json'))
        self.assertEqual(len(archive), 2)
        rejected = [json.loads(path.read_bytes()) for path in archive]
        self.assertTrue(all(not item['truncated'] for item in rejected))
        self.assertEqual([json.loads(base64.b64decode(item['replyBase64']))['evidenceDigest'] for item in rejected],
                         ['wrong digest 1', 'wrong digest 2'])
        self.assertFalse((archive[0].parent/'verdict.json').exists())

    def test_identical_shader_evidence_gets_independent_review_retries(self):
        worker = self.ignored_worker()
        (self.job/'captured.png').write_bytes(b'capture')
        worker.save(attemptID='initial')
        frame = self.base/'frame.png'
        calls = []
        outcome = {'shaderID': 'alpha'}
        evidence = self.job/'evidence'/'attempt-1'
        sources = {'before': 'same before', 'after': 'same after'}

        def review(prompt, schema, label, images):
            stamp = schema['properties']['evidenceDigest']['enum'][0]
            initial = not any(prior_label == label for prior_label, _ in calls)
            calls.append((label, stamp))
            raw = json.dumps(dict(passed=True, reason='fixture', evidenceDigest='wrong' if initial else stamp))
            (self.job/(label + '-reply.json')).write_text(raw)
            return json.loads(raw)

        with patch.object(worker, 'codex_candidate_turn', side_effect=review), \
                patch.object(worker, 'render_sample', return_value=frame), contextlib.redirect_stdout(io.StringIO()):
            for shader_id in ('alpha', 'beta'):
                worker.review_shader(shader_id, sources, outcome, evidence, {}, 'same tool')
        self.assertEqual([label for label, _ in calls], ['review-alpha', 'review-alpha', 'review-beta', 'review-beta'])
        self.assertNotEqual(calls[0][1], calls[2][1])
        for shader_id in ('alpha', 'beta'):
            self.assertTrue((evidence/shader_id/'verdict.json').exists())
            self.assertTrue((evidence/shader_id/'rejected-verdict-1.json').exists())

    def test_rejected_review_archive_is_bounded_and_marks_truncation(self):
        worker = worker_module.Worker(self.config, self.job)
        (self.job/'review-alpha-reply.json').write_bytes(b'x' * worker_module.REVIEW_REPLY_ARCHIVE_BYTES)
        worker.archive_rejected_review('review-alpha', self.job, 1)
        archive = (self.job/'rejected-verdict-1.json').read_bytes()
        self.assertLessEqual(len(archive), worker_module.REVIEW_REPLY_ARCHIVE_BYTES)
        self.assertTrue(json.loads(archive)['truncated'])

    def test_invalid_reviewer_verdict_resumes_with_one_read_only_attempt(self):
        self.codex.write_text(CODEX.replace("'passed':not fail_once", "'passed':'yes'"))
        worker = worker_module.Worker(self.config, self.job)
        run_codex = worker.codex
        review_calls = 0

        def codex(prompt, schema, label, *args, **kwargs):
            nonlocal review_calls
            if label.startswith('review-'):
                review_calls += 1
                if review_calls == 2:
                    raise worker_module.WorkerInterrupted(15)
            return run_codex(prompt, schema, label, *args, **kwargs)

        with patch.object(worker, 'codex', side_effect=codex), contextlib.redirect_stdout(io.StringIO()), \
                self.assertRaises(worker_module.WorkerInterrupted):
            worker.perform()
        self.assertIn(b'+EDIT', worker.read_candidate_checkpoint()[0])
        code, events = self.run_worker()
        self.assertEqual(code, 1, events)
        self.assertEqual(events[-1]['failureKind'], 'requestFailedWithFilesRetained')
        self.assertFalse(events[-1]['recoveryRequired'])
        self.assertEqual(sum('read-only' in call['args'] for call in self.invocations()), 2)
        self.assertEqual((self.job/'implementation-count').read_text(), '1')
        self.assertEqual(self.git(self.root, 'status', '--porcelain'), '')
        self.assertIn(b'+EDIT', worker.read_candidate_checkpoint()[0])

    def test_removed_context_is_recreated_under_unused_id(self):
        self.git(self.root,'rm','-r','shaders/alpha')
        (self.root/'index.json').write_text(json.dumps({'defaultShaderID':'beta','shaders':['beta'],'collections':[]}))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Remove captured shader');self.git(self.root,'push','origin','main')
        code,events=self.run_worker();self.assertEqual(code,0,events)
        result=self.result(events);self.assertEqual(result['shaderID'],'gamma');self.assertEqual(result['outputKind'],'new')
        self.assertFalse((self.root/'shaders/alpha').exists())

    def test_stale_performance_evidence_optimizes_latest_without_tv_update(self):
        self.request.update(purpose='performance',origin='automatic',performance={'sourceHash':'old','framesPerSecond':[20]*10,'gpuMilliseconds':[40],'device':'TV'})
        self.save_request()
        (self.root/'shaders/alpha/body.metal').write_text('INTERVENING LATEST\n');self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Latest version');self.git(self.root,'push','origin','main')
        code,events=self.run_worker();self.assertEqual(code,0,events)
        first=self.invocations()[0]
        self.assertIn('captured-old-version',first['prompt'])
        evidence=json.loads(next((self.job/'evidence').glob('*/manifest.json')).read_text())
        before=next(e for e in evidence if e['variant']=='before')
        self.assertEqual(before['sourceHash'],worker_module.digest('COMMON\nINTERVENING LATEST\nFRAGMENT\n'))

    def test_data_only_attribution_update_is_allowed_but_not_weakened(self):
        worker=worker_module.Worker(self.config,self.job);worker.request=self.request;worker.save(base=self.base_sha)
        (self.root/'authoring.json').write_text(json.dumps({"schemaVersion":1,"sourceRequirements":{"shaders/alpha/body.metal":["Author","New notice"]},"upstreamRequirements":{"source":{"license":"MIT"}},"regressionProfiles":[]}))
        worker.scope()
        (self.root/'authoring.json').write_text(json.dumps({"schemaVersion":1,"sourceRequirements":{"shaders/alpha/body.metal":[]},"upstreamRequirements":{"source":{"license":"MIT"}},"regressionProfiles":[]}))
        with self.assertRaisesRegex(worker_module.CandidateError,'weakened'):worker.scope()

    def test_activation_repair_keeps_new_classification_and_same_request(self):
        self.request['prompt']='new';self.save_request();code,events=self.run_worker();self.assertEqual(code,0,events)
        first=self.result(events)
        (self.job/'repair.json').write_text(json.dumps({'shaderID':'gamma','diagnostic':'Activation failed'}))
        code,repaired=self.run_worker();self.assertEqual(code,0,repaired)
        result=self.result(repaired);self.assertEqual(result['outputKind'],'new');self.assertEqual(result['shaderID'],'gamma')
        self.assertNotEqual(result['commitSHA'],first['commitSHA'])
        self.assertEqual(self.git(self.root,'log','--format=%B').count(self.request['id']),2)

    def test_activation_repair_resolves_upstream_conflict_under_its_published_id(self):
        import textwrap

        self.request['prompt'] = 'new'
        self.save_request()
        code, events = self.run_worker()
        self.assertEqual(code, 0, events)
        first = self.result(events)
        worker_module.write(self.job/'repair.json', {'shaderID': 'gamma', 'diagnostic': 'Activation failed'})
        self.codex.write_text(CODEX.replace(
            "    if status=='completed':",
            textwrap.indent(textwrap.dedent('''\
                if 'resolvedRestoreConflicts' in schema['properties']:
                    context = json.loads('{' + prompt.split('\\n{', 1)[1])
                    conflicts = context['restoreConflicts']
                    assert [entry['path'] for entry in conflicts] == ['shaders/gamma/body.metal']
                    assert 'retainedShaderID' not in conflicts[0]
                    assert 'retain its ID' in prompt
                    assert '<<<<<<<' in before and 'UPSTREAM' in before and 'REPAIRED' in before
                    assert count in (2, 3, 4)
                    if count == 2:
                        status, changed, question = 'needsClarification', False, 'Keep the upstream detail?'
                    if count == 3:
                        assert (directory/'answer.json').exists()
                    resolved = 'REPAIRED\\nUPSTREAM\\n/*\\n========================================\\n*/\\n'
                    Path('shaders/gamma/body.metal').write_text(before if count < 4 else resolved)
                '''), '    ') + "    if status=='completed':").replace(
                    "    elif (directory/'repair.json').exists() and mode=='new':\n",
                    "    elif (directory/'repair.json').exists() and mode=='new':\n"
                    "        before = Path('shaders/gamma/body.metal').read_text()\n").replace(
                    "    print(json.dumps({'type':'thread.started'",
                    "    if 'resolvedRestoreConflicts' in schema['properties']:\n"
                    "        output['resolvedRestoreConflicts'] = [entry['path'] for entry in conflicts]\n"
                    "    print(json.dumps({'type':'thread.started'"))
        worker = worker_module.Worker(self.config, self.job)
        worker.request = self.request
        worker.save(base=first['commitSHA'])
        name = 'shaders/gamma/body.metal'
        (self.root/name).write_text('REPAIRED\n')
        worker.save_patch()
        # Resume the parked candidate after the user updates their own checkout.
        (self.root/name).write_text('UPSTREAM\n')
        (self.root/'shaders/beta/body.metal').write_text('INTERVENING\n')
        self.git(self.root, 'commit', '-am', 'Update checkout after parking the repair')
        self.git(self.root, 'push', 'origin', 'main')
        worker_module.write(self.job/'restore-conflicts.json', {name: {'path': name, 'retainedShaderID': 'gamma'}})

        code, paused = self.run_worker()
        self.assertEqual(code, 0, paused)
        self.assertTrue(any(event.get('question') == 'Keep the upstream detail?' for event in paused))
        self.assertTrue((self.job/'restore-conflicts.json').exists())
        self.assertEqual(json.loads((self.job/'checkpoint.json').read_text())['outcome']['shaderID'], 'gamma')
        self.assertFalse(self.git(self.root, 'diff', '--name-only', '--diff-filter=U').strip())
        worker_module.write(self.job/'answer.json', 'Keep it')
        code, events = self.run_worker()

        self.assertEqual(code, 0, events)
        repaired = self.result(events)
        self.assertEqual((repaired['outputKind'], repaired['shaderID']), ('new', 'gamma'))
        self.assertNotEqual(repaired['commitSHA'], first['commitSHA'])
        self.assertEqual(self.git(self.root, 'show', 'origin/main:shaders/gamma/body.metal'),
                         'REPAIRED\nUPSTREAM\n/*\n========================================\n*/\n')
        self.assertEqual(self.git(self.root, 'show', 'origin/main:shaders/beta/body.metal'), 'INTERVENING\n')
        self.assertTrue(any(event['event'] == 'log' and 'Remove merge conflict markers' in event['text'] for event in events))
        self.assertEqual((self.job/'implementation-count').read_text(), '4')

    def test_unchanged_activation_repair_keeps_prior_change_without_empty_commit(self):
        code,events=self.run_worker();self.assertEqual(code,0,events);first=self.result(events)
        (self.job/'repair.json').write_text(json.dumps({'shaderID':'alpha','diagnostic':'Retry activation'}))
        code,repaired=self.run_worker();self.assertEqual(code,0,repaired)
        result=self.result(repaired);self.assertTrue(result['changed']);self.assertEqual(result['commitSHA'],first['commitSHA'])
        self.assertEqual(self.git(self.root,'rev-list','--count','origin/main').strip(),'2')

    def test_editing_unlisted_existing_shader_keeps_id_and_publishes_it(self):
        (self.root/'index.json').write_text(json.dumps({'defaultShaderID':'alpha','shaders':['alpha'],'collections':[]}))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Unlist beta');self.git(self.root,'push','origin','main')
        self.request['prompt']='named';self.save_request()
        code,events=self.run_worker();self.assertEqual(code,0,events)
        result=self.result(events);self.assertEqual(result['outputKind'],'edited');self.assertEqual(result['shaderID'],'beta')
        self.assertEqual(json.loads((self.root/'index.json').read_text())['shaders'],['alpha','beta'])

    def test_visual_source_hashes_preserve_exact_utf8_and_crlf_bytes(self):
        for name,value in [('shared/common.metal',b'COMMON\r\n'),('shaders/alpha/body.metal',b'ALPHA\r\n'),('shared/fragment.metal',b'FRAGMENT\r\n')]:
            (self.root/name).write_bytes(value)
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','CRLF source');self.git(self.root,'push','origin','main')
        code,events=self.run_worker();self.assertEqual(code,0,events)
        evidence=json.loads(next((self.job/'evidence').glob('*/manifest.json')).read_text())
        before=next(e for e in evidence if e['shaderID']=='alpha' and e['variant']=='before')
        after=next(e for e in evidence if e['shaderID']=='alpha' and e['variant']=='after')
        self.assertEqual(before['sourceHash'],worker_module.digest(b'COMMON\r\nALPHA\r\nFRAGMENT\r\n'))
        source=b''.join((self.root/name).read_bytes() for name in ('shared/common.metal','shaders/alpha/body.metal','shared/fragment.metal'))
        self.assertEqual(after['sourceHash'],worker_module.digest(source))
        self.assertEqual(Path(after['path']).parent.joinpath('source.metal').read_bytes(),source)

    def test_external_dirty_checkout_is_preserved(self):
        (self.root/'shaders/alpha/body.metal').write_text('USER WORK\n')
        code,events=self.run_worker();self.assertNotEqual(code,0)
        failure = next(event for event in events if event['event'] == 'failure')
        self.assertIn('on the Mac, then submit again', failure['message'])
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_text(),'USER WORK\n')

    def test_host_skips_all_local_hooks_without_changing_configuration(self):
        hooks=self.base/'configured-hooks';hooks.mkdir()
        for name in ('post-checkout','pre-commit','prepare-commit-msg','commit-msg','post-commit','pre-push'):
            hook=hooks/name
            hook.write_text('#!/bin/sh\ntouch "'+str(self.base/'hook-ran')+'"\nexit 1\n');hook.chmod(0o755)
        self.git(self.root,'config','core.hooksPath',str(hooks))
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertFalse((self.base/'hook-ran').exists())
        self.assertEqual(self.git(self.root,'config','core.hooksPath').strip(),str(hooks))
        result=self.result(events)
        self.assertEqual(self.git(self.root,'show',result['commitSHA']+':shaders/alpha/body.metal'),'EDIT\n')
        self.assertTrue((self.job/'candidate-manifest.json').exists())

    def test_git_clean_filter_cannot_publish_different_bytes(self):
        (self.root/'.gitattributes').write_text('shaders/*/body.metal filter=request-fixture\n')
        self.git(self.root,'add','.gitattributes');self.git(self.root,'commit','-m','Filter declaration');self.git(self.root,'push','origin','main')
        baseline=self.git(self.root,'rev-parse','HEAD').strip()
        executable=self.base/'clean-filter'
        executable.write_text('#!'+sys.executable+'\nimport sys\nsys.stdout.write(sys.stdin.read().replace("EDIT", "FILTERED"))\n');executable.chmod(0o755)
        self.git(self.root,'config','filter.request-fixture.clean',str(executable))
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertTrue(any('Committed tree differs' in e.get('message','') for e in events))
        self.assertEqual(self.git(self.root,'rev-parse','origin/main').strip(),baseline)
        self.assertEqual(self.git(self.root,'status','--porcelain').strip(),'')

    def test_staged_forbidden_file_and_new_source_manifest(self):
        worker=worker_module.Worker(self.config,self.job);worker.request=self.request;worker.save(base=self.base_sha)
        before=worker.fingerprint()
        (self.root/'tools/library.py').write_text('pass\n');self.git(self.root,'add','tools/library.py')
        with self.assertRaisesRegex(worker_module.CandidateError,'Forbidden'):worker.scope()
        self.assertNotEqual(worker.fingerprint(),before)
        self.git(self.root,'reset','--hard',self.base_sha)
        self.request['prompt']='new';self.save_request()
        code,events=self.run_worker();self.assertEqual(code,0,events)
        manifest=json.loads((self.job/'candidate-manifest.json').read_text())
        self.assertEqual(manifest['shaders/gamma/body.metal']['hash'],worker_module.digest(b'NEW\n'))

    def test_failed_activation_repair_retains_owned_changes_and_preserves_publication(self):
        code,events=self.run_worker();self.assertEqual(code,0,events)
        previous=self.result(events)
        checkpoint=json.loads((self.job/'checkpoint.json').read_text());checkpoint.pop('attemptID')
        (self.job/'checkpoint.json').write_text(json.dumps(checkpoint))
        (self.job/'repair.json').write_text(json.dumps({'shaderID':'alpha','diagnostic':'Activation failure'}))
        self.codex.write_text('#!'+sys.executable+'\nfrom pathlib import Path\nPath("shaders/alpha/body.metal").write_text("UNPUBLISHED\\n")\nraise SystemExit(1)\n')
        code,failed=self.run_worker();self.assertNotEqual(code,0)
        self.assertTrue(failed[-1]['recoveryRequired'])
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_bytes(), b'UNPUBLISHED\n')
        self.assertIn(b'+UNPUBLISHED', worker_module.Worker(self.config, self.job).read_candidate_checkpoint()[0])
        self.assertEqual(self.git(self.root,'rev-parse','origin/main').strip(),previous['commitSHA'])
        self.assertTrue((self.root/'.git/holodeck-request-owner.json').exists())
        previous_record = json.loads((self.job/'worker-result.json').read_text())
        self.assertEqual({key: value for key, value in previous_record.items() if key != 'attemptID'}, previous)
        self.codex.write_text(CODEX.replace("if (directory/'repair.json').exists() and mode=='edit':mode='unchanged'",
                                            "assert Path('shaders/alpha/body.metal').read_text() == 'UNPUBLISHED\\n'")
                              .replace("write_text('EDIT\\n')", "write_text('REPAIRED\\n')"))
        code, recovered = self.run_worker()
        self.assertEqual(code, 0, recovered)
        self.assertEqual(self.git(self.root, 'show', 'origin/main:shaders/alpha/body.metal'), 'REPAIRED\n')
        self.codex.write_text(CODEX)
        self.job=self.base/'next-request';self.job.mkdir()
        self.request['id']=str(uuid.uuid4());self.request['prompt']='named';self.save_request()
        code,next_events=self.run_worker();self.assertEqual(code,0,next_events)

    def test_activation_repair_lost_push_ack_recovers_without_duplicate_commit(self):
        self.request['prompt']='new';self.save_request();code,events=self.run_worker();self.assertEqual(code,0,events)
        previous=self.result(events)
        (self.job/'repair.json').write_text(json.dumps({'attemptID':str(uuid.uuid4()),'shaderID':'gamma','diagnostic':'Activation failure'}))
        original_git=self.config['git'];wrapper=self.base/'git-lost-ack'
        wrapper.write_text('#!'+sys.executable+'\nimport os,signal,subprocess,sys\nresult=subprocess.run(['+repr(original_git)+',*sys.argv[1:]])\nif "push" in sys.argv and result.returncode==0: os.kill(os.getppid(),signal.SIGKILL)\nraise SystemExit(result.returncode)\n');wrapper.chmod(0o755)
        self.config['git']=str(wrapper);self.config_path.write_text(json.dumps(self.config))
        code,interrupted=self.run_worker();self.assertNotEqual(code,0)
        current=self.git(self.root,'rev-parse','origin/main').strip();self.assertNotEqual(current,previous['commitSHA'])
        count=len(self.invocations())
        self.config['git']=original_git;self.config_path.write_text(json.dumps(self.config))
        code,recovered=self.run_worker();self.assertEqual(code,0,recovered)
        self.assertEqual(self.result(recovered)['commitSHA'],current)
        self.assertEqual(self.result(recovered)['outputKind'],'new')
        self.assertEqual(len(self.invocations()),count)
        self.assertEqual(self.git(self.root,'rev-list','--count','origin/main').strip(),'3')
        self.assertFalse((self.job/'repair.json').exists())

    def test_failed_pristine_baseline_does_not_invoke_codex_or_restore_patch(self):
        (self.root/'.fixture-validation.json').write_text(json.dumps({'fail':True}))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Broken baseline');self.git(self.root,'push','origin','main')
        (self.job/'untracked.json').write_text(json.dumps({'shaders/gamma/body.metal':base64.b64encode(b'PARKED').decode()}))
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertFalse((self.job/'invocations.jsonl').exists())
        self.assertFalse((self.root/'shaders/gamma/body.metal').exists())
        self.assertEqual(self.git(self.root,'status','--porcelain').strip(),'')

    def test_host_outage_after_baseline_is_operational_without_another_codex_call(self):
        outage=self.base/'host-outage'
        (self.root/'.fixture-validation.json').write_text(json.dumps({'outage':str(outage)}))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Outage-aware fixture');self.git(self.root,'push','origin','main')
        self.codex.write_text(CODEX.replace("if status=='completed':", "Path("+repr(str(outage))+ ").touch()\n    if status=='completed':"))
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertEqual((self.job/'implementation-count').read_text(),'1')
        self.assertEqual(self.git(self.root,'status','--porcelain').strip(),'')
        self.assertTrue(any('Baseline or host validation failed' in e.get('message','') for e in events))

    def test_candidate_defects_continue_without_attempt_limit(self):
        self.codex.write_text(CODEX.replace("mode=='repair' and count==1", "mode=='repair' and count<5"))
        self.request['prompt']='repair';self.save_request()
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertEqual((self.job/'implementation-count').read_text(),'5')
        self.assertEqual(len([e for e in events if e.get('stage')=='repairing']),4)

    def test_new_bad_remote_baseline_fails_raced_request_without_reimplementation(self):
        upstream=self.base/'upstream';self.git(self.base,'clone','-b','main',self.remote,upstream)
        self.git(upstream,'config','user.name','Upstream');self.git(upstream,'config','user.email','upstream@example.invalid')
        advanced=[]
        def race(event):
            if event['event']=='preparePublication' and not advanced:
                (upstream/'.fixture-validation.json').write_text(json.dumps({'fail':True}))
                self.git(upstream,'add','--all');self.git(upstream,'commit','-m','Broken new baseline');self.git(upstream,'push','origin','main');advanced.append(True)
        code,events=self.run_worker(race);self.assertNotEqual(code,0)
        self.assertEqual((self.job/'implementation-count').read_text(),'1')
        self.assertEqual(self.git(self.root,'status','--porcelain').strip(),'')

    def test_render_host_outage_does_not_repair_shader_indefinitely(self):
        outage=self.base/'gpu-outage'
        self.tool.write_text(TOOL.replace("Path(sys.argv[3]).write_bytes", "if Path("+repr(str(outage))+").exists(): raise SystemExit(1)\nPath(sys.argv[3]).write_bytes"))
        self.codex.write_text(CODEX.replace("if status=='completed':", "Path("+repr(str(outage))+ ").touch()\n    if status=='completed':"))
        self.request['prompt']='new';self.save_request()
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertEqual((self.job/'implementation-count').read_text(),'1')
        self.assertEqual(self.git(self.root,'status','--porcelain').strip(),'')
        self.assertTrue(any('Baseline rendering or host GPU failed' in e.get('message','') for e in events))

    def test_lost_ack_adopts_verified_commit_when_workspace_is_newer_main(self):
        code,events=self.run_worker();self.assertEqual(code,0,events);published=self.result(events)
        count=len(self.invocations());(self.job/'worker-result.json').unlink()
        (self.root/'shaders/beta/body.metal').write_text('NEWER MAIN\n')
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Later unrelated shader');self.git(self.root,'push','origin','main')
        code,recovered=self.run_worker();self.assertEqual(code,0,recovered)
        self.assertEqual(self.result(recovered)['commitSHA'],published['commitSHA'])
        self.assertEqual((self.root/'shaders/beta/body.metal').read_text(),'NEWER MAIN\n')
        self.assertEqual(len(self.invocations()),count)


    def ignored_worker(self):
        (self.root/'.gitignore').write_text('ignored/\n')
        self.git(self.root,'add','.gitignore');self.git(self.root,'commit','-m','Ignore scratch')
        self.git(self.root,'push','origin','main')
        directory=self.root/'ignored';directory.mkdir()
        (directory/'original').write_bytes(b'original');(directory/'original').chmod(0o600)
        (directory/'deleted').write_bytes(b'keep')
        worker=worker_module.Worker(self.config,self.job);worker.request=self.request
        worker.save(base=self.git(self.root,'rev-parse','HEAD').strip())
        worker_module.write(worker.owner,{'id':self.request['id'],'directory':str(self.job)})
        return worker

    def test_ignored_changes_and_special_files_are_untouched_across_restart(self):
        worker=self.ignored_worker();frozen=worker.fingerprint()
        (self.root/'ignored/original').write_bytes(b'modified')
        (self.root/'ignored/deleted').unlink()
        (self.root/'ignored/new').write_bytes(b'new data')
        (self.root/'ignored/link').symlink_to(self.base/'nonexistent')
        os.mkfifo(self.root/'ignored/pipe')
        nested=self.root/'ignored/dep';nested.mkdir();self.git(nested,'init')
        sock=socket.socket(socket.AF_UNIX);self.addCleanup(sock.close)
        sock.bind(str(self.root/'ignored/socket'))
        legacy=self.job/'ignored-baseline.json';legacy.write_text('unreadable legacy metadata')
        (self.job/'ignored-backup').mkdir();(self.job/'ignored-backup/evidence').write_bytes(b'retained')
        worker.scope();self.assertEqual(worker.fingerprint(),frozen)
        restarted=worker_module.Worker(self.config,self.job);restarted.request=self.request;restarted.clean()
        self.assertEqual((self.root/'ignored/original').read_bytes(),b'modified')
        self.assertFalse((self.root/'ignored/deleted').exists())
        self.assertEqual((self.root/'ignored/new').read_bytes(),b'new data')
        self.assertTrue((self.root/'ignored/link').is_symlink())
        self.assertTrue((self.root/'ignored/pipe').exists());self.assertTrue((self.root/'ignored/socket').exists())
        self.assertTrue((nested/'.git').is_dir());self.assertFalse(worker.owner.exists())
        self.assertEqual(legacy.read_text(),'unreadable legacy metadata')
        self.assertEqual((self.job/'ignored-backup/evidence').read_bytes(),b'retained')

    def test_parking_preserves_ignored_edits_and_candidate_patch(self):
        worker=self.ignored_worker()
        (self.root/'ignored/original').write_bytes(b'modified')
        (self.root/'shaders/alpha/body.metal').write_text('PARKED\n')
        worker.park()
        self.assertEqual((self.root/'ignored/original').read_bytes(),b'modified')
        worker.restore_patch()
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_text(),'PARKED\n')

    def test_interrupted_cleanup_retries_only_owned_empty_shader_directories(self):
        worker = self.ignored_worker()
        empty = self.root/'shaders/gamma'
        retained = self.root/'shaders/retained'
        unrelated = self.root/'shaders/unrelated'
        for directory in (empty, retained, unrelated):
            directory.mkdir()
        for directory in (empty, retained):
            (directory/'body.metal').write_text('UNPUBLISHED\n')
        ignored = retained/'ignored/source'
        ignored.parent.mkdir()
        ignored.write_text('keep ignored source')

        with patch.object(worker_module.os, 'rmdir', side_effect=worker_module.WorkerInterrupted(15)):
            with self.assertRaises(worker_module.WorkerInterrupted):
                worker.clean()
        self.assertTrue(empty.is_dir())
        self.assertFalse(list(empty.iterdir()))
        self.assertTrue(worker.owner.exists())

        restarted = worker_module.Worker(self.config, self.job)
        restarted.request = self.request
        restarted.clean()
        self.assertFalse(empty.exists())
        self.assertEqual(ignored.read_text(), 'keep ignored source')
        self.assertTrue(unrelated.is_dir())
        self.assertTrue((self.root/'shaders/alpha/metadata.json').is_file())
        self.assertFalse(restarted.owner.exists())

    def test_cleanup_inventory_includes_invalid_and_empty_request_directories(self):
        worker = self.ignored_worker()
        preserved = self.root/'shaders/preserved'; preserved.mkdir()
        worker_module.write(self.job/'baseline-directories.json',
                            {'id': self.request['id'], 'paths': sorted(worker.shader_directories())})
        invalid = self.root/'shaders/Thanksgiving_Hearth'; invalid.mkdir()
        (invalid/'body.metal').write_text('not published')
        empty = self.root/'shaders/renamed-away'; (empty/'nested').mkdir(parents=True)
        ignored = self.root/'shaders/keep/ignored'; ignored.mkdir(parents=True)

        worker.clean()

        self.assertFalse(invalid.exists())
        self.assertFalse(empty.exists())
        self.assertTrue(ignored.is_dir())
        self.assertTrue(preserved.is_dir())

    def test_cleanup_rejects_other_target_revision_before_touching_files(self):
        worker = self.ignored_worker()
        base = self.git(self.root, 'rev-parse', 'HEAD')
        remote = self.base/'upstream'
        self.git(self.base, 'clone', '-b', 'main', self.remote, remote)
        up_dir = remote/'shaders/gamma'; up_dir.mkdir()
        (up_dir/'body.metal').write_text('UPSTREAM\n')
        self.git(remote, 'add', '--all')
        self.git(remote, '-c', 'user.name=Upstream', '-c', 'user.email=upstream@example.invalid',
                 'commit', '-m', 'Track lowercase shader')
        self.git(remote, 'push', 'origin', 'main')
        self.git(self.root, 'fetch', 'origin', 'main')
        local = self.root/'shaders/GAMMA'; local.mkdir()
        (local/'body.metal').write_text('LOCAL\n')

        with self.assertRaisesRegex(worker_module.CleanupError, 'checkout changed during the request'):
            worker.clean(revision=self.git(self.root, 'rev-parse', 'origin/main').strip())
        self.assertEqual(self.git(self.root, 'rev-parse', 'HEAD'), base)
        self.assertEqual((local/'body.metal').read_text(), 'LOCAL\n')

    def test_malformed_cleanup_record_fails_before_reset(self):
        worker = self.ignored_worker()
        candidate = self.root/'shaders/alpha/body.metal'; candidate.write_text('KEEP\n')
        for value in ('shaders/foo', ['shaders/../outside'], [42]):
            with self.subTest(value=value):
                worker_module.write(worker.owner, {'id': self.request['id'], 'directory': str(self.job),
                                                    'pendingShaderDirectories': value})
                with self.assertRaises(worker_module.CleanupError):
                    worker.clean()
                self.assertEqual(candidate.read_text(), 'KEEP\n')

    def test_legacy_pending_cleanup_does_not_resave_the_reset_checkout(self):
        worker = self.ignored_worker()
        legacy = self.root/'shaders/legacy'
        legacy.mkdir()
        data = base64.b64encode(b'LEGACY CANDIDATE\n').decode()
        worker_module.write(self.job/'untracked.json', {'shaders/legacy/body.metal': data})
        worker_module.write(worker.owner, {'id': self.request['id'], 'directory': str(self.job),
                                            'pendingShaderDirectories': ['shaders/legacy']})

        worker.synchronize()

        self.assertEqual((legacy/'body.metal').read_text(), 'LEGACY CANDIDATE\n')

    def test_failed_request_with_busy_cleanup_emits_recovery_required(self):
        worker = self.ignored_worker()
        output = io.StringIO()
        with patch.object(worker_module, 'Worker', return_value=worker), \
                patch.object(worker, 'perform', side_effect=worker_module.OperationalError('authoring failed')), \
                patch.object(worker_module.fcntl, 'flock', side_effect=BlockingIOError('lease taken')), \
                patch.object(worker_module.os, 'setsid'), patch.object(worker_module.signal, 'signal'), \
                patch.object(sys, 'argv', [str(SCRIPT), 'run', str(self.config_path), str(self.job)]), \
                contextlib.redirect_stdout(output):
            with self.assertRaises(SystemExit):
                worker_module.main()

        failure = [json.loads(line) for line in output.getvalue().splitlines()][-1]
        self.assertEqual(failure['failureKind'], 'checkoutCleanup')
        self.assertTrue(failure['recoveryRequired'])
        self.assertIn('lease taken', failure['message'])
        self.assertTrue(worker.owner.exists())

    def test_checkpoint_write_failures_preserve_live_edits_and_the_previous_snapshot(self):
        worker = self.ignored_worker()
        candidate = self.root/'shaders/alpha/body.metal'
        addition = self.root/'shaders/extra/body.metal'
        addition.parent.mkdir()
        journal = self.job/worker_module.CANDIDATE_CHECKPOINT
        backup = self.job/worker_module.PREVIOUS_CANDIDATE_CHECKPOINT
        original_write = worker_module.write

        for boundary in ('file sync', 'rename', 'directory sync'):
            with self.subTest(boundary=boundary):
                candidate.write_text('OLDER TRACKED\n')
                addition.write_text('OLDER ADDITION\n')
                worker.save_patch()
                previous = journal.read_bytes()
                candidate.write_text('LIVE TRACKED\n')
                addition.write_text('LIVE ADDITION\n')

                def fail_candidate_write(path, *args, **kwargs):
                    if path != journal:
                        return original_write(path, *args, **kwargs)
                    failure = OSError(errno.EIO, 'injected ' + boundary + ' failure')
                    if boundary == 'file sync':
                        fault = patch.object(worker_module.os, 'fsync', side_effect=failure)
                    elif boundary == 'rename':
                        fault = patch.object(Path, 'replace', side_effect=failure)
                    else:
                        fault = patch.object(worker_module, 'sync_directory', side_effect=failure)
                    with fault:
                        return original_write(path, *args, **kwargs)

                with patch.object(worker, 'perform', side_effect=worker.park), \
                        patch.object(worker_module, 'write', side_effect=fail_candidate_write):
                    failure = self.worker_failure(worker)

                self.assertEqual(failure['failureKind'], 'checkoutCleanup')
                self.assertTrue(failure['recoveryRequired'])
                self.assertIn('injected ' + boundary, failure['message'])
                self.assertEqual(candidate.read_text(), 'LIVE TRACKED\n')
                self.assertEqual(addition.read_text(), 'LIVE ADDITION\n')
                self.assertFalse(worker.has_pending_cleanup(worker.owned_record()))
                self.assertEqual(backup.read_bytes(), previous)
                if boundary == 'directory sync':
                    self.assertNotEqual(journal.read_bytes(), previous)
                    journal.unlink()
                    _, additions, _ = worker.read_candidate_checkpoint()
                    self.assertEqual(additions['shaders/extra/body.metal'][0], b'OLDER ADDITION\n')
                else:
                    self.assertEqual(journal.read_bytes(), previous)

                worker = worker_module.Worker(self.config, self.job)
                worker.request = self.request
                worker.synchronize()
                self.assertEqual(candidate.read_text(), 'LIVE TRACKED\n')
                self.assertEqual(addition.read_text(), 'LIVE ADDITION\n')
                self.assertFalse(backup.exists())

    def test_git_errors_during_checkpoint_capture_hold_live_candidate_for_retry(self):
        worker = self.ignored_worker()
        candidate = self.root/'shaders/alpha/body.metal'
        journal = self.job/worker_module.CANDIDATE_CHECKPOINT
        for fault in (worker_module.OperationalError('git diff failed'), subprocess.TimeoutExpired('git diff', 60)):
            with self.subTest(fault=type(fault).__name__):
                candidate.write_text('OLDER\n')
                worker.save_patch()
                previous = journal.read_bytes()
                candidate.write_text('LIVE\n')
                git = worker.git

                def fail_diff(*args, **kwargs):
                    if args[:2] == ('diff', '--binary'):
                        raise fault
                    return git(*args, **kwargs)

                with patch.object(worker, 'perform', side_effect=worker.park), patch.object(worker, 'git', side_effect=fail_diff):
                    failure = self.worker_failure(worker)
                self.assertEqual(failure['failureKind'], 'checkoutCleanup')
                self.assertTrue(failure['recoveryRequired'])
                self.assertIn('Cannot save the candidate checkpoint', failure['message'])
                self.assertEqual(journal.read_bytes(), previous)
                self.assertEqual(candidate.read_text(), 'LIVE\n')
                self.assertFalse(worker.has_pending_cleanup(worker.owned_record()))

                worker = worker_module.Worker(self.config, self.job)
                worker.request = self.request
                worker.synchronize()
                self.assertEqual(candidate.read_text(), 'LIVE\n')

    def test_foreign_owner_preserves_both_requests_when_run_or_replay_is_blocked(self):
        worker = self.ignored_worker()
        candidate = self.root/'shaders/alpha/body.metal'
        candidate.write_text('PARKED A\n')
        worker.save(verificationRepair={'diagnostic': 'Keep A work'})
        worker.park()
        journal = self.job/worker_module.CANDIDATE_CHECKPOINT
        original = journal.read_bytes(), (self.job/'checkpoint.json').read_bytes()
        other = self.base/'other'
        other.mkdir()
        other_id = str(uuid.uuid4())
        other_evidence = other/'candidate-checkpoint.json'
        other_evidence.write_text('Parked B evidence')
        worker_module.write(worker.owner, {'id': other_id, 'directory': str(other)})
        candidate.write_text('LIVE B\n')
        with patch.object(worker, 'perform', side_effect=worker_module.OperationalError('Failure before the ownership check')):
            self.worker_failure(worker)

        for replay in (False, True):
            with self.subTest(replay=replay):
                if replay:
                    worker_module.write(self.job/'worker-result.json', {'outputKind': 'edited', 'shaderID': 'alpha'})
                failure = self.worker_failure(worker)
                self.assertEqual(failure['failureKind'], 'checkoutCleanup')
                self.assertTrue(failure['recoveryRequired'])
                self.assertIn('Recover that request first', failure['message'])
                self.assertEqual((journal.read_bytes(), (self.job/'checkpoint.json').read_bytes()), original)
                self.assertEqual(json.loads(worker.owner.read_text())['id'], other_id)
                self.assertEqual(candidate.read_text(), 'LIVE B\n')
                self.assertEqual(other_evidence.read_text(), 'Parked B evidence')

    def test_interrupted_checkpoint_removal_cannot_fall_back_to_an_older_snapshot(self):
        worker = self.ignored_worker()
        journal = self.job/worker_module.CANDIDATE_CHECKPOINT
        backup = self.job/worker_module.PREVIOUS_CANDIDATE_CHECKPOINT
        legacy = self.job/'changes.patch'
        worker_module.write(journal, {'patch': base64.b64encode(b'current').decode(), 'untracked': {}})
        worker_module.write(backup, {'patch': base64.b64encode(b'old').decode(), 'untracked': {}})
        legacy.write_bytes(b'legacy')
        unlink = Path.unlink

        def interrupt(path, *args, **kwargs):
            if path == journal:
                raise worker_module.WorkerInterrupted(15)
            return unlink(path, *args, **kwargs)

        with patch.object(Path, 'unlink', interrupt), self.assertRaises(worker_module.WorkerInterrupted):
            worker.clear_candidate_checkpoint()
        self.assertFalse(backup.exists())
        self.assertFalse(legacy.exists())
        self.assertEqual(worker.read_candidate_checkpoint(), (b'current', {}, None))
        worker.clear_candidate_checkpoint()
        self.assertEqual(worker.read_candidate_checkpoint(), (b'', {}, None))

    def test_saved_patch_ignores_user_diff_settings(self):
        worker = self.ignored_worker()
        candidate = self.root/'shaders/alpha/body.metal'
        baseline = b'a\nb\nc\nd\ne\nf\ng\n'
        candidate.write_bytes(baseline)
        self.git(self.root, 'commit', '-am', 'Give the edit surrounding context')
        self.git(self.root, 'push', 'origin', 'main')
        worker.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip())
        replacement = baseline.replace(b'd\n', b'CANDIDATE   \n')
        candidate.write_bytes(replacement)
        driver = self.base/'external-diff'
        driver.write_text('#!/bin/sh\nprintf "external driver output\\n"\n')
        driver.chmod(0o755)
        self.git(self.root, 'config', 'diff.external', str(driver))
        self.git(self.root, 'config', 'diff.noprefix', 'true')
        self.git(self.root, 'config', 'color.ui', 'always')
        self.git(self.root, 'config', 'diff.context', '0')
        before = worker.fingerprint()
        for whitespace in ('fix', 'error'):
            with self.subTest(whitespace=whitespace):
                self.git(self.root, 'config', 'apply.whitespace', whitespace)
                worker.park()
                saved, _, _ = worker.read_candidate_checkpoint()
                self.assertTrue(saved.startswith(b'diff --git a/shaders/alpha/body.metal b/shaders/alpha/body.metal'))
                self.assertIn(b'@@ -1,7 +1,7 @@', saved)
                worker.synchronize()
                self.assertEqual(candidate.read_bytes(), replacement)
                self.assertEqual(worker.fingerprint(), before)
                self.assertFalse((self.job/'restore-conflicts.json').exists())

    def test_patch_fallback_respects_whitespace_in_context_despite_user_config(self):
        worker = self.ignored_worker()
        name = 'shaders/alpha/body.metal'
        source = self.base/'patch-source'
        self.git(self.base, 'clone', '-b', 'main', self.remote, source)
        self.git(source, 'config', 'user.name', 'Request Tests')
        self.git(source, 'config', 'user.email', 'request-tests@example.invalid')
        (source/name).write_bytes(b'one a\nbase\nthree\n')
        self.git(source, 'commit', '-am', 'Foreign patch context')
        (source/name).write_bytes(b'one a\ncandidate\nthree\n')
        patch_bytes = self.git(source, 'diff', '--binary', '--unified=3', 'HEAD', '--', name).encode()
        upstream = b'one\ta\nbase\nthree\n'
        (self.root/name).write_bytes(upstream)
        self.git(self.root, 'commit', '-am', 'Use tabs in patch context')
        self.git(self.root, 'config', 'apply.ignoreWhitespace', 'change')
        (self.job/'changes.patch').write_bytes(patch_bytes)
        inherited = worker.git('apply', '--check', '--3way', '--whitespace=nowarn', '-',
                               input=patch_bytes, check=False, raw=True)
        self.assertEqual(inherited.returncode, 0, inherited.stderr)
        self.assertIn(b'Falling back to direct application', inherited.stderr)

        with contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(worker.restore_patch())
        self.assertEqual((self.root/name).read_bytes(), upstream)
        self.assertIn(worker_module.TRACKED_PATCH_CONFLICT, worker.restore_conflicts(None))

    def test_opaque_legacy_patch_requires_an_independently_known_target(self):
        worker = self.ignored_worker()
        original = b'An old diff Git cannot parse\n'
        (self.job/'changes.patch').write_bytes(original)
        worker.capture_legacy_candidate_ids()
        with self.assertRaisesRegex(worker_module.CleanupError, 'target cannot be verified'):
            worker.restore_patch()
        generic = worker_module.TRACKED_PATCH_CONFLICT
        self.assertIn(generic, worker.restore_conflicts(None))

        worker.request['purpose'] = 'performance'
        self.assertTrue(worker.restore_patch())
        conflicts = worker.restore_conflicts(None)
        self.assertEqual(conflicts[generic]['requiredShaderID'], 'alpha')
        reply = {'shaderID': 'beta', 'outputKind': 'edited', 'resolvedRestoreConflicts': [generic]}
        with self.assertRaisesRegex(worker_module.CandidateError, 'original shader'):
            worker.accept_restore_resolution(reply, conflicts)
        worker.accept_restore_resolution({**reply, 'shaderID': 'alpha'}, conflicts)
        self.assertEqual(worker.read_candidate_checkpoint()[0], original)

    def test_retained_shader_links_are_compared_without_following_them(self):
        worker = self.ignored_worker()
        auxiliary = self.root/'shaders/beta/source-link'
        auxiliary.symlink_to('../alpha/body.metal')
        self.git(self.root, 'add', 'shaders/beta/source-link')
        self.git(self.root, 'commit', '-m', 'Track upstream auxiliary link')
        worker.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip())
        name = 'shaders/beta/source-link'
        conflicts = {name: {'retainedShaderID': 'beta'}}
        reply = {'shaderID': 'alpha', 'outputKind': 'edited', 'resolvedRestoreConflicts': [name]}
        worker.accept_restore_resolution(reply, conflicts)
        body = self.root/'shaders/beta/body.metal'
        body.unlink()
        body.symlink_to('../alpha/body.metal')
        with self.assertRaisesRegex(worker_module.CandidateError, 'Preserve the upstream shader file'):
            worker.accept_restore_resolution(reply, conflicts)

    def test_legacy_zero_context_patch_failure_retains_exact_conflict_evidence(self):
        worker = self.ignored_worker()
        candidate = self.root/'shaders/alpha/body.metal'
        candidate.write_bytes(b'a\nb\nc\nd\ne\nf\ng\n')
        self.git(self.root, 'commit', '-am', 'Give the legacy edit surrounding context')
        worker.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip())
        candidate.write_bytes(b'a\nb\nc\nCHANGED\ne\nf\ng\n')
        original = worker.git('diff', '--binary', '--unified=0', 'HEAD', raw=True)
        (self.job/'changes.patch').write_bytes(original)
        worker.clean()

        with contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(worker.restore_patch())

        conflict = worker.restore_conflicts(None)[worker_module.TRACKED_PATCH_CONFLICT]
        evidence = json.loads(Path(conflict['evidenceFile']).read_text())
        self.assertEqual(base64.b64decode(evidence['patch']), original)
        self.assertEqual((self.job/'changes.patch').read_bytes(), original)
        self.assertEqual(candidate.read_bytes(), b'a\nb\nc\nd\ne\nf\ng\n')

    def test_custom_conflict_markers_and_moved_head_are_rejected_before_index_changes(self):
        worker = self.ignored_worker()
        name = 'shaders/alpha/body.metal'
        candidate = self.root/name
        attributes = self.root/'.gitattributes'
        attributes.write_text(f'{name} conflict-marker-size=11\n')
        self.git(self.root, 'add', '.gitattributes')
        self.git(self.root, 'commit', '-m', 'Use custom marker width')
        conflicts = {name: {'path': name}}
        outcome = {'outputKind': 'edited', 'shaderID': 'alpha', 'resolvedRestoreConflicts': [name]}
        candidate.write_text('>>>>>>>>>>> theirs\n')
        before = self.git(self.root, 'ls-files', '--stage')
        with self.assertRaisesRegex(worker_module.CleanupError, 'checkout changed during the request'):
            worker.accept_restore_resolution(outcome, conflicts)
        self.assertEqual(self.git(self.root, 'ls-files', '--stage'), before)

        worker.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip())
        with self.assertRaisesRegex(worker_module.CandidateError, 'Remove merge conflict markers'):
            worker.accept_restore_resolution(outcome, conflicts)
        candidate.write_text('/*\n>>>>>>>\n>>>>>>> heading\n===========\n========================================\n*/\n')
        worker.accept_restore_resolution(outcome, conflicts)
        self.assertEqual(self.git(self.root, 'ls-files', '--stage'), before)

    def test_tracked_conflict_marker_widths_accumulate_and_survive_attribute_changes(self):
        worker = self.ignored_worker()
        name = 'shaders/alpha/body.metal'
        candidate = self.root/name
        candidate.write_text('CANDIDATE\n')
        worker.park()
        attributes = self.root/'.gitattributes'
        conflicted_contents = []

        for widths in ([7], [7, 11]):
            width = widths[-1]
            if width != 7:
                attributes.write_text(f'{name} conflict-marker-size=+{width}\n')
            candidate.write_text(f'UPSTREAM {width}\n')
            self.git(self.root, 'add', '--all')
            self.git(self.root, 'commit', '-m', f'Change upstream body with marker width {width}')
            worker.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip())
            worker.mark_checkout(parked=True)
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertTrue(worker.restore_owned_patch())
            self.assertEqual(worker.restore_conflicts(None)[name]['markerWidths'], widths)
            conflicted_contents.append(candidate.read_bytes())
            self.assertTrue(conflicted_contents[-1].startswith(b'<' * width + b' '))
            worker.clean()

        attributes.write_text(f'{name} conflict-marker-size=13\n')
        self.git(self.root, 'add', '.gitattributes')
        self.git(self.root, 'commit', '-m', 'Change marker width again before recovery')
        restarted = worker_module.Worker(self.config, self.job)
        restarted.request = self.request
        restarted.save(base=self.git(self.root, 'rev-parse', 'HEAD').strip())
        conflicts = restarted.restore_conflicts(None)
        outcome = {'outputKind': 'edited', 'shaderID': 'alpha', 'resolvedRestoreConflicts': [name]}
        for contents in conflicted_contents:
            candidate.write_bytes(contents)
            self.assertFalse(restarted.unmerged_paths())
            with self.assertRaisesRegex(worker_module.CandidateError, 'Remove merge conflict markers'):
                restarted.accept_restore_resolution(outcome, conflicts)

        candidate.write_bytes(b'/*\n|| base\n>>>>>>>>>>>>>>>> theirs\n<<<<<<<<\n========\n>>>>>>>>\n*/\n')
        restarted.accept_restore_resolution(outcome, conflicts)
        candidate.write_bytes(b'<<<<<<<<<<< older\nleft\n||||||||||| original\nbase\n===========\nright\n>>>>>>>>>>> newer\n')
        with self.assertRaisesRegex(worker_module.CandidateError, 'Remove merge conflict markers'):
            restarted.accept_restore_resolution(outcome, conflicts)
        conflicts[name].pop('markerWidths')
        candidate.write_bytes(b'>>>>>>>>>>> theirs\n')
        with self.assertRaisesRegex(worker_module.CandidateError, 'Remove merge conflict markers'):
            restarted.accept_restore_resolution(outcome, conflicts)
        candidate.write_text('/*\n=======\n===========\n========================================\n*/\n')
        restarted.accept_restore_resolution(outcome, conflicts)

    def test_large_cleanup_inventory_keeps_owner_small_and_checkpoint_survives_reset(self):
        worker = self.ignored_worker()
        candidate = self.root/'shaders/alpha/body.metal'; candidate.write_text('KEEP\n')
        directories = [f"shaders/unused-{number:04d}-{'x' * 55}" for number in range(1100)]
        for name in directories:
            (self.root/name).mkdir()
        worker_module.write(self.job/'baseline-directories.json', {'id': self.request['id'], 'paths': []})
        git = worker.git

        def interrupt_after_reset(*args, **kwargs):
            result = git(*args, **kwargs)
            if args[:3] == ('read-tree', '--reset', '-u'):
                raise worker_module.WorkerInterrupted(15)
            return result

        with patch.object(worker, 'git', side_effect=interrupt_after_reset):
            with self.assertRaises(worker_module.WorkerInterrupted):
                worker.park()
        self.assertLess(worker.owner.stat().st_size, 65536)
        self.assertGreater((self.job/'checkout-cleanup.json').stat().st_size, 65536)
        restarted = worker_module.Worker(self.config, self.job)
        restarted.request = self.request
        restarted.synchronize()
        self.assertEqual(candidate.read_text(), 'KEEP\n')
        self.assertFalse(any((self.root/name).exists() for name in directories))

    def test_resume_reclaims_palette_temp_and_quarantines_links(self):
        worker = self.ignored_worker()
        candidate = self.root/'shaders/alpha/body.metal'; candidate.write_text('KEEP\n')
        name = 'shaders/alpha/.metadata.json-' + ('a' * 32) + '.tmp'
        (self.root/name).write_text('partial temp')
        worker_module.write(self.job/'palette-temp.json', {'id': self.request['id'], 'path': name})
        outside = self.base/'external'; outside.write_text('keep external')
        link = self.root/'shaders/alpha/link'; link.symlink_to(outside)

        worker.synchronize()

        self.assertEqual(candidate.read_text(), 'KEEP\n')
        self.assertEqual(outside.read_text(), 'keep external')
        self.assertFalse(link.is_symlink())
        self.assertFalse((self.root/name).exists())
        self.assertIn('shaders/alpha/link', worker.checkpoint['scopeRecovery'])

    def test_interruption_during_restore_replays_the_whole_checkpoint(self):
        worker = self.ignored_worker()
        tracked = self.root/'shaders/alpha/body.metal'; tracked.write_text('TRACKED\n')
        added = self.root/'shaders/new/metadata.json'; added.parent.mkdir(); added.write_text('NEW FILE\n')
        worker.park()
        with patch.object(worker, 'record_restore_conflicts', side_effect=worker_module.WorkerInterrupted(15)):
            with self.assertRaises(worker_module.WorkerInterrupted):
                worker.synchronize()
        self.assertTrue(json.loads(worker.owner.read_text())['checkpointParked'])
        self.assertEqual(added.read_text(), 'NEW FILE\n')

        restarted = worker_module.Worker(self.config, self.job)
        restarted.request = self.request
        restarted.synchronize()

        self.assertEqual(tracked.read_text(), 'TRACKED\n')
        self.assertEqual(added.read_text(), 'NEW FILE\n')
        self.assertFalse(json.loads(worker.owner.read_text())['checkpointParked'])
        self.assertFalse((self.job/'restore-conflicts.json').exists())

    def test_ignored_agent_edits_survive_clarification_success_and_failure(self):
        self.ignored_worker()
        self.codex.write_text(CODEX.replace("count_file.write_text(str(count))", "count_file.write_text(str(count)); Path('ignored/original').write_text('agent data'); Path('ignored/deleted').unlink(missing_ok=True); Path('ignored/new').write_text('agent output')"))
        self.request['prompt']='ambiguous';self.save_request()
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertTrue(any(e['event']=='clarification' for e in events))
        self.assertEqual((self.root/'ignored/original').read_text(),'agent data')
        (self.job/'answer.json').write_text(json.dumps({'answer':'Edit'}))
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertFalse((self.root/'ignored/deleted').exists())
        self.assertEqual((self.root/'ignored/new').read_text(),'agent output')
        (self.job/'repair.json').write_text(json.dumps({'attemptID':'failure','shaderID':'alpha','diagnostic':'fixture'}))
        self.codex.write_text(self.codex.read_text().replace("if status=='completed':", "Path('ignored/original').write_text('failed attempt data'); raise SystemExit(1)\n    if status=='completed':"))
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertEqual((self.root/'ignored/original').read_text(),'failed attempt data')

    def test_host_ignored_outputs_do_not_trigger_shader_repair(self):
        self.ignored_worker().clean()
        (self.root/'.fixture-validation.json').write_text(json.dumps({'writeIgnoredOutput':True}))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Validator output fixture');self.git(self.root,'push','origin','main')
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertEqual((self.job/'implementation-count').read_text(),'1')
        self.assertTrue((self.root/'ignored/host-output').exists())

    def test_ignored_publication_input_cannot_be_published(self):
        (self.root/'.gitignore').write_text('shaders/gamma/\n')
        self.git(self.root,'add','.gitignore');self.git(self.root,'commit','-m','Ignored new shader');self.git(self.root,'push','origin','main')
        before=self.git(self.root,'rev-parse','origin/main')
        self.request['prompt']='new';self.save_request()
        self.codex.write_text(CODEX.replace("count_file.write_text(str(count))", "count_file.write_text(str(count))\n    if count>1: raise SystemExit(1)"))
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertTrue(any('Publication input must be included' in e.get('text','') for e in events),events)
        self.assertFalse(any(e['event']=='preparePublication' for e in events))
        self.assertEqual(self.git(self.root,'rev-parse','origin/main'),before)

    def detached_setup_worker(self):
        (self.root/'setup-fixture.txt').write_text('setup')
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Setup fixture');self.git(self.root,'push','origin','main')
        worker=worker_module.Worker(self.config,self.job)
        worker.checkout_identity.write_text('checkout-fixture')
        owner={'id':self.request['id'],'directory':str(self.job.resolve())};worker_module.write(worker.owner,owner)
        self.config['detachedOwner']={'requestID':self.request['id'],'directory':str(self.job),'repository':str(self.root),'checkoutID':'checkout-fixture'}
        worker.codex=lambda *args,**kwargs:{'imageDescription':'Fixture'}
        worker.require_checker()
        return worker,owner

    def test_detached_owner_retires_only_after_successful_setup(self):
        worker,owner=self.detached_setup_worker()
        worker.require_checker()
        with patch.object(worker_module,'run',return_value=subprocess.CompletedProcess([],0,json.dumps({'interfaceVersion':1,'checkerVersion':'1.0.0'}),'')):
            worker.preflight()
        self.assertFalse(worker.owner.exists())
        self.assertEqual(worker.checkout_identity.read_text(),'checkout-fixture')

    def test_detached_setup_rejects_dirty_foreign_and_failed_checks(self):
        worker,owner=self.detached_setup_worker()
        (self.root/'shaders/alpha/body.metal').write_text('dirty')
        with self.assertRaisesRegex(worker_module.OperationalError,'uncommitted'): worker.preflight()
        self.assertEqual(json.loads(worker.owner.read_text()),owner)
        self.git(self.root,'checkout','--','shaders/alpha/body.metal')
        self.config['detachedOwner']['checkoutID']='foreign'
        with self.assertRaisesRegex(worker_module.OperationalError,'owned checkout'): worker.preflight()
        self.config['detachedOwner']['checkoutID']='checkout-fixture'
        with patch.object(worker_module,'run',side_effect=worker_module.OperationalError('fixture tools failed')):
            with self.assertRaisesRegex(worker_module.OperationalError,'fixture tools failed'): worker.preflight()
        self.assertEqual(json.loads(worker.owner.read_text()),owner)
        with (worker.gitdir/'holodeck-requests.lock').open('w') as lease:
            fcntl.flock(lease,fcntl.LOCK_EX|fcntl.LOCK_NB)
            with self.assertRaises(BlockingIOError):worker.preflight()

    def test_detached_setup_rejects_copy_and_move_with_identical_identity(self):
        original,owner=self.detached_setup_worker()
        copied=self.base/'copied-checkout';shutil.copytree(self.root,copied)
        config=dict(self.config,repository=str(copied))
        copy=worker_module.Worker(config,self.job)
        with self.assertRaisesRegex(worker_module.OperationalError,'owned checkout'): copy.preflight()
        self.assertEqual(json.loads(copy.owner.read_text()),owner)
        self.assertEqual(json.loads(original.owner.read_text()),owner)
        self.assertEqual(copy.checkout_identity.read_text(),original.checkout_identity.read_text())
        moved=self.base/'moved-checkout';self.root.rename(moved)
        worker=worker_module.Worker(dict(self.config,repository=str(moved)),self.job)
        with self.assertRaisesRegex(worker_module.OperationalError,'owned checkout'): worker.preflight()
        self.assertEqual(json.loads(worker.owner.read_text()),owner)

    def test_detached_setup_accepts_canonical_alias_and_rejects_missing_proof(self):
        original,owner=self.detached_setup_worker()
        proof=self.config.pop('detachedOwner')
        with self.assertRaisesRegex(worker_module.OperationalError,'owned checkout'): original.preflight()
        self.assertEqual(json.loads(original.owner.read_text()),owner)
        alias=self.base/'checkout-alias';alias.symlink_to(self.root,target_is_directory=True)
        proof['repository']=str(alias);self.config['detachedOwner']=proof
        worker=worker_module.Worker(dict(self.config,repository=str(alias)),self.job)
        worker.codex=lambda *args,**kwargs:{'imageDescription':'Fixture'}
        worker.require_checker()
        with patch.object(worker_module,'run',return_value=subprocess.CompletedProcess([],0,json.dumps({'interfaceVersion':1,'checkerVersion':'1.0.0'}),'')):
            worker.preflight()
        self.assertFalse(original.owner.exists())

    def test_unrelated_crlf_checkout_is_supported_without_weakening_source_proof(self):
        (self.root/'notes.txt').write_bytes(b'notes\n')
        (self.root/'.gitattributes').write_text('notes.txt text eol=crlf\n')
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Unrelated EOL rule');self.git(self.root,'push','origin','main')
        (self.root/'notes.txt').unlink();self.git(self.root,'checkout','--','notes.txt')
        self.assertEqual((self.root/'notes.txt').read_bytes(),b'notes\r\n')
        self.assertFalse(self.git(self.root,'status','--porcelain'))
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertEqual(self.git(self.root,'show','HEAD:notes.txt'),'notes\n')

    def test_unrelated_smudge_filter_and_ignored_executable_bits_are_supported(self):
        executable=self.base/'filter';executable.write_text('#!'+sys.executable+'\nimport sys\nsys.stdout.write(sys.stdin.read().replace("POINTER", "EXPANDED"))\n');executable.chmod(0o755)
        self.git(self.root,'config','filter.fixture.smudge',str(executable))
        self.git(self.root,'config','filter.fixture.clean','cat')
        (self.root/'unrelated.bin').write_text('POINTER\n')
        (self.root/'.gitattributes').write_text('unrelated.bin filter=fixture\n')
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Unrelated filter');self.git(self.root,'push','origin','main')
        (self.root/'unrelated.bin').unlink();self.git(self.root,'checkout','--','unrelated.bin')
        # A real LFS clean filter maps expanded content back to its pointer.
        clean=self.base/'clean';clean.write_text('#!'+sys.executable+'\nimport sys\nsys.stdout.write(sys.stdin.read().replace("EXPANDED", "POINTER"))\n');clean.chmod(0o755)
        self.git(self.root,'config','filter.fixture.clean',str(clean))
        self.git(self.root,'config','core.fileMode','false');(self.root/'tools/library.py').chmod(0o654)
        self.assertFalse(self.git(self.root,'status','--porcelain'))
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertEqual((self.root/'unrelated.bin').read_text(),'EXPANDED\n')

    def test_source_checkout_conversion_and_submodules_fail_before_codex(self):
        (self.root/'.gitattributes').write_text('shared/*.metal text eol=crlf\n')
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Unsupported source conversion');self.git(self.root,'push','origin','main')
        (self.root/'shared/common.metal').unlink();self.git(self.root,'checkout','--','shared/common.metal')
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertTrue(any('Publication input checkout bytes differ' in e.get('message','') for e in events))
        self.assertFalse((self.job/'invocations.jsonl').exists())
        (self.root/'.gitattributes').unlink();self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Remove conversion')
        self.git(self.root,'update-index','--add','--cacheinfo','160000,'+self.base_sha+',submodule')
        self.git(self.root,'commit','-m','Submodule');self.git(self.root,'push','origin','main')
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertTrue(any('Submodules' in e.get('message','') for e in events))
        self.assertFalse((self.job/'invocations.jsonl').exists())

    def test_signalled_candidate_validator_repairs_after_baseline_succeeds(self):
        (self.root/'.fixture-validation.json').write_text(json.dumps({'signalIfEdited':True}))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Signalled candidate fixture');self.git(self.root,'push','origin','main')
        self.codex.write_text(CODEX.replace("write_text('EDIT\\n')", "write_text('EDIT\\n' if count == 1 else 'FIXED\\n')"))
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertEqual((self.job/'implementation-count').read_text(),'2')
        self.assertEqual(self.git(self.root,'show','HEAD:shaders/alpha/body.metal'),'FIXED\n')

    def test_candidate_timeout_repeats_same_operation_on_pristine_baseline(self):
        from unittest.mock import patch
        worker=self.ignored_worker()
        (self.root/'shaders/alpha/body.metal').write_text('EDIT\n')
        observed=[]
        def operation(command,*args,**kwargs):
            text=(self.root/'shaders/alpha/body.metal').read_text();observed.append(text)
            if text=='EDIT\n':raise subprocess.TimeoutExpired(command,600)
            return subprocess.CompletedProcess(command,0,'','')
        worker.require_checker()
        with patch.object(worker_module,'run',side_effect=operation):
            with self.assertRaises(worker_module.VerificationError) as failure:worker.technical()
            worker.save(attemptID='initial')
            worker.remember_verification_failure(failure.exception, {'shaderID': 'alpha'}, 'verification')
        self.assertEqual(observed,['EDIT\n','ALPHA\n'])
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_text(),'EDIT\n')

    def test_review_and_preview_selection_share_pinned_baseline_reads(self):
        worker = worker_module.Worker(self.config, self.job)
        worker.save(base=self.base_sha)
        before_ids = set(worker.baseline_ids())
        outcome = {"shaderID": "alpha"}

        with patch.object(worker, "git", wraps=worker.git) as git:
            self.assertIsNotNone(worker.visual_sources("alpha", outcome, before_ids))
            self.assertIsNone(worker.visual_sources("beta", outcome, before_ids))
            self.assertEqual(worker.required_previews(outcome), ["alpha"])

            # The same baseline is valid, but a candidate helper edit affects both shaders.
            (self.root / "shared/common.metal").write_text("CHANGED\n")
            self.assertEqual(worker.visual_sources("beta", outcome, before_ids), {
                "before": "COMMON\nBETA\nFRAGMENT\n",
                "after": "CHANGED\nBETA\nFRAGMENT\n",
            })
            self.assertEqual(worker.required_previews(outcome), ["alpha", "beta"])

        reads = [call.args[1] for call in git.call_args_list if call.args[0] == "show"]
        self.assertCountEqual(reads, [
            f"{self.base_sha}:shared/common.metal",
            f"{self.base_sha}:shared/fragment.metal",
            f"{self.base_sha}:shaders/alpha/body.metal",
            f"{self.base_sha}:shaders/alpha/metadata.json",
            f"{self.base_sha}:shaders/beta/body.metal",
            f"{self.base_sha}:shaders/beta/metadata.json",
        ])

    def test_baseline_blob_cache_follows_the_pinned_commit(self):
        worker = worker_module.Worker(self.config, self.job)
        worker.save(base=self.base_sha)
        original = "COMMON\nALPHA\nFRAGMENT\n"
        self.assertEqual(worker.source("alpha", self.base_sha), original)
        self.assertEqual(worker.source("alpha", "HEAD"), original)

        (self.root / "shared/common.metal").write_text("UPSTREAM\n")
        self.git(self.root, "commit", "-am", "Update the baseline helper")
        new_base = self.git(self.root, "rev-parse", "HEAD").strip()
        updated = "UPSTREAM\nALPHA\nFRAGMENT\n"
        self.assertEqual(worker.source("alpha", "HEAD"), updated)
        worker.save(base=new_base)
        self.assertEqual(worker.source("alpha", new_base), updated)
        self.assertIsNone(worker.visual_sources("alpha", {"shaderID": "beta"}, {"alpha", "beta"}))
        self.assertEqual(worker.required_previews({"shaderID": "beta"}), ["beta"])
        self.assertEqual(worker.source("alpha", self.base_sha), original)

    def test_required_previews_follow_source_changes_and_survive_result_recovery(self):
        self.request['prompt']='helper';self.save_request()
        code,events=self.run_worker();self.assertEqual(code,0,events)
        event=next(e for e in events if e['event']=='preparePublication')
        self.assertEqual(set(event['requiredPreviewShaderIDs']),{'alpha','beta'})
        code,events=self.run_worker();self.assertEqual(code,0,events)
        self.assertEqual(next(e for e in events if e['event']=='preparePublication')['requiredPreviewShaderIDs'],event['requiredPreviewShaderIDs'])

    def test_bootstrap_is_read_only_and_does_not_require_remote_or_codex(self):
        self.git(self.root,'remote','set-url','origin',str(self.base/'unavailable.git'))
        before=self.git(self.root,'rev-parse','HEAD')
        code,events=self.run_worker(mode='publication');self.assertEqual(code,0,events)
        self.assertTrue(any(e['event']=='publicationReady' for e in events))
        self.assertEqual(next(e for e in events if e['event']=='preparePublication')['requiredPreviewShaderIDs'],[])
        self.assertEqual(self.git(self.root,'rev-parse','HEAD'),before)
        self.assertFalse(self.git(self.root,'status','--porcelain'))
        self.assertFalse((self.job/'invocations.jsonl').exists())
        (self.root/'shaders/alpha/body.metal').write_text('dirty')
        code,events=self.run_worker(mode='publication');self.assertNotEqual(code,0)
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_text(),'dirty')

    def test_bootstrap_refuses_temporary_checkout_lease(self):
        entered=self.base/'lease-entered'
        wrapper=self.base/'blocked-publication.py'
        wrapper.write_text(f"""import importlib.util,sys
from pathlib import Path
spec=importlib.util.spec_from_file_location('worker',{str(SCRIPT)!r})
worker=importlib.util.module_from_spec(spec);spec.loader.exec_module(worker)
original=worker.fcntl.flock
def gated(fd,operation):
    Path({str(entered)!r}).touch()
    original(fd,operation)
worker.fcntl.flock=gated
sys.argv=[{str(SCRIPT)!r},'publication',{str(self.config_path)!r},{str(self.job)!r}]
worker.main()
""")
        with (self.root/'.git/holodeck-requests.lock').open('w') as lease:
            fcntl.flock(lease,fcntl.LOCK_EX)
            process=subprocess.Popen([sys.executable,'-B','-u',str(wrapper)],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
            self.addCleanup(lambda: process.kill() if process.poll() is None else None)
            deadline=time.monotonic()+5
            while not entered.exists() and process.poll() is None and time.monotonic()<deadline: time.sleep(.005)
            self.assertTrue(entered.exists())
            stdout,stderr=process.communicate('{"ok":true}\n',timeout=5)
            self.assertNotEqual(process.returncode,0,stdout+stderr)
            self.assertIn('Checkout is busy in another process',stdout)
            fcntl.flock(lease,fcntl.LOCK_UN)

    def test_clean_filter_cannot_hide_a_forbidden_workspace_edit(self):
        original=(self.root/'tools/library.py').read_text()
        executable=self.base/'hide-change'
        executable.write_text('#!'+sys.executable+'\nimport sys\nsys.stdin.read()\nsys.stdout.write('+repr(original)+')\n');executable.chmod(0o755)
        (self.root/'.gitattributes').write_text('tools/library.py filter=hide\n')
        self.git(self.root,'config','filter.hide.clean',str(executable))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Unrelated clean filter');self.git(self.root,'push','origin','main')
        worker=worker_module.Worker(self.config,self.job);worker.request=self.request
        worker.save(base=self.git(self.root,'rev-parse','HEAD').strip())
        worker_module.write(worker.owner,{'id':self.request['id'],'directory':str(self.job)})
        worker_module.write(self.job/'baseline-workspace.json',worker.candidate_manifest())
        frozen=worker.fingerprint()
        (self.root/'tools/library.py').write_text('print("forbidden validation logic")\n')
        self.assertFalse(self.git(self.root,'diff','--name-only','HEAD'))
        with self.assertRaisesRegex(worker_module.CandidateError,'Forbidden'):worker.scope()
        self.assertNotEqual(worker.fingerprint(),frozen)
        worker.clean()
        self.assertEqual((self.root/'tools/library.py').read_text(),original)

    def test_clean_filter_hidden_source_change_cannot_be_published_with_metadata(self):
        executable=self.base/'hide-source'
        executable.write_text('#!'+sys.executable+'\nimport sys\nsys.stdin.read()\nsys.stdout.write("ALPHA\\n")\n');executable.chmod(0o755)
        (self.root/'.gitattributes').write_text('shaders/alpha/body.metal filter=hide-source\n')
        self.git(self.root,'config','filter.hide-source.clean',str(executable))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Source clean fixture');self.git(self.root,'push','origin','main')
        baseline=self.git(self.root,'rev-parse','HEAD')
        self.codex.write_text(CODEX.replace("if mode=='helper':", "meta_path=Path(f'shaders/{sid}/metadata.json');meta=json.loads(meta_path.read_text());meta['description']='candidate metadata';meta_path.write_text(json.dumps(meta))\n        if mode=='helper':"))
        code,events=self.run_worker();self.assertNotEqual(code,0,events)
        self.assertTrue(any('Committed tree differs' in event.get('message','') for event in events),events)
        self.assertEqual(self.git(self.root,'rev-parse','origin/main'),baseline)
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_text(),'ALPHA\n')

    def test_failed_new_baseline_preserves_ignored_files_created_after_publication(self):
        (self.root/'.gitignore').write_text('ignored/\n')
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Ignored scratch');self.git(self.root,'push','origin','main')
        code,events=self.run_worker();self.assertEqual(code,0,events)
        (self.root/'ignored').mkdir();(self.root/'ignored/user-data').write_bytes(b'created after publication')
        (self.root/'.fixture-validation.json').write_text(json.dumps({'fail':True}))
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Broken new baseline');self.git(self.root,'push','origin','main')
        (self.job/'repair.json').write_text(json.dumps({'attemptID':'new','shaderID':'alpha','diagnostic':'Repair activation'}))
        code,events=self.run_worker();self.assertNotEqual(code,0)
        self.assertEqual((self.root/'ignored/user-data').read_bytes(),b'created after publication')

    def test_authoring_profiles_and_inventory_shape_are_protected(self):
        worker=worker_module.Worker(self.config,self.job);worker.request=self.request;worker.save(base=self.base_sha)
        original=json.loads((self.root/'authoring.json').read_text())
        for change in ({'regressionProfiles':['unknown']}, {'schemaVersion':2}, {'sourceRequirements':{}}, {'upstreamRequirements':{}}, {'sourceRequirements':{'unrelated.metal':[]}}):
            (self.root/'authoring.json').write_text(json.dumps(dict(original,**change)))
            with self.assertRaises(worker_module.CandidateError):worker.scope()
        (self.root/'authoring.json').write_text('{"schemaVersion":1,"schemaVersion":2}')
        with self.assertRaises(worker_module.CandidateError):worker.scope()

    def test_candidate_checker_exit_two_requires_baseline_classification(self):
        worker=worker_module.Worker(self.config,self.job);worker.request=self.request;worker.save(base=self.base_sha, attemptID='initial')
        worker.mark_checkout(parked=False)
        marker=self.base/'executed'
        (self.root/'tools/library.py').write_text('from pathlib import Path\nPath('+repr(str(marker))+').touch()\n')
        worker.technical(baseline=True)
        self.assertFalse(marker.exists())
        self.tool.write_text(TOOL.replace("if args[:2] == ['library', 'validate']:", "if args[:2] == ['library', 'validate']: raise SystemExit(2)\nif False:"))
        with self.assertRaises(worker_module.VerificationError) as failure:worker.technical()
        with self.assertRaisesRegex(worker_module.OperationalError,'Baseline or host validation failed'):
            worker.remember_verification_failure(failure.exception, {'shaderID': 'alpha'}, 'verification')

    def test_attribution_checkout_conversion_fails_before_codex(self):
        file=self.root/'authoring.json';file.write_text(file.read_text()+'\n')
        (self.root/'.gitattributes').write_text('authoring.json text eol=crlf\n')
        self.git(self.root,'add','--all');self.git(self.root,'commit','-m','Attribution conversion fixture');self.git(self.root,'push','origin','main')
        file.unlink();self.git(self.root,'checkout','--','authoring.json')
        self.assertIn(b'\r\n',file.read_bytes())
        self.assertFalse(self.git(self.root,'status','--porcelain').strip())
        code,events=self.run_worker();self.assertNotEqual(code,0,events)
        self.assertTrue(any('checkout bytes differ' in e.get('message','') for e in events),events)
        self.assertFalse((self.job/'invocations.jsonl').exists())

    def test_setup_rejects_old_python_before_reporting_checker_ready(self):
        worker,owner=self.detached_setup_worker()
        calls=[]
        def incompatible(command,*args,**kwargs):
            calls.append(command)
            if '-c' in command:
                self.assertIn('-I',command)
                self.assertEqual(kwargs['timeout'],5)
                self.assertFalse(kwargs['check'])
                return subprocess.CompletedProcess(command,1,'','')
            return subprocess.CompletedProcess(command,0,'','')
        with patch.object(worker_module,'run',side_effect=incompatible), patch.object(worker_module.sys,'version_info',(3,8,0)):
            with self.assertRaisesRegex(worker_module.OperationalError,'Python 3.9 or later'):worker.preflight()
        self.assertFalse(any('info' in command for command in calls))
        self.assertEqual(json.loads(worker.owner.read_text()),owner)

    def test_cleanup_quarantines_type_changes_and_preserves_external_targets(self):
        for kind in ('directory', 'fifo', 'link', 'parent-link'):
            with self.subTest(kind=kind):
                worker=worker_module.Worker(self.config,self.job);worker.request=self.request;worker.save(base=self.base_sha)
                worker_module.write(worker.owner,{'id':self.request['id'],'directory':str(self.job)})
                worker_module.write(self.job/'baseline-workspace.json',worker.candidate_manifest(compare_baseline=False))
                source=self.root/'shaders/alpha/body.metal'
                outside=self.base/('outside-'+kind);outside.mkdir();(outside/'kept').write_text('preserved')
                if kind=='parent-link':
                    shutil.rmtree(source.parent);source.parent.symlink_to(outside,target_is_directory=True)
                else:
                    source.unlink()
                    if kind=='directory':source.mkdir();(source/'kept').write_text('preserved')
                    elif kind=='fifo':os.mkfifo(source)
                    else:source.symlink_to(outside/'kept')
                worker.clean()
                self.assertEqual(source.read_text(),'ALPHA\n')
                self.assertEqual((outside/'kept').read_text(),'preserved')
                self.assertFalse(worker.owner.exists())
                self.assertTrue(list((worker.gitdir/'holodeck-recovery'/self.job.name).glob('*.json')))

    def test_publication_rejects_fifo_and_symlink_metadata_without_reading(self):
        worker=worker_module.Worker(self.config,self.job)
        metadata=self.root/'shaders/alpha/metadata.json';original=metadata.read_bytes()
        for kind in ('fifo','link'):
            metadata.unlink()
            if kind=='fifo':os.mkfifo(metadata)
            else:metadata.symlink_to(self.root/'index.json')
            started=time.monotonic()
            with self.assertRaises((worker_module.CandidateError,OSError)):worker.publication_inputs()
            self.assertLess(time.monotonic()-started,1)
            metadata.unlink();metadata.write_bytes(original)

    def test_symlink_manifest_hashes_link_bytes(self):
        worker=worker_module.Worker(self.config,self.job);worker.save(base=self.base_sha)
        link=self.root/'safe-link';link.symlink_to(self.base/'missing-outside')
        record=worker.candidate_manifest()['safe-link']
        self.assertEqual(record['oid'],worker.blob_oid(os.fsencode(str(self.base/'missing-outside'))))

    def test_publication_lock_contention_is_immediate_and_actionable(self):
        worker=worker_module.Worker(self.config,self.job)
        with (worker.gitdir/'holodeck-requests.lock').open('w') as lock:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
            started=time.monotonic()
            with self.assertRaisesRegex(worker_module.OperationalError,'Checkout is busy in another process'):worker.prepare_current()
            self.assertLess(time.monotonic()-started,1)

    def test_validation_stages_have_independent_budgets_and_exit_two_reprobes_same_stage(self):
        worker=self.ignored_worker();(self.root/'shaders/alpha/body.metal').write_text('EDIT\n')
        calls=[]
        def validate(command,*args,**kwargs):
            phase='--gpu-only' if '--gpu-only' in command else '--compile'
            text=(self.root/'shaders/alpha/body.metal').read_text()
            calls.append((phase,kwargs['timeout'],text))
            return subprocess.CompletedProcess(command,2 if phase=='--gpu-only' and text=='EDIT\n' else 0,'candidate probe timed out','')
        worker.require_checker()
        with patch.object(worker_module,'run',side_effect=validate):
            with self.assertRaises(worker_module.VerificationError) as failure:worker.technical()
            worker.save(attemptID='initial')
            worker.remember_verification_failure(failure.exception, {'shaderID': 'alpha'}, 'verification')
        self.assertEqual([(c[0],c[1]) for c in calls],[('--compile',600),('--gpu-only',600),('--gpu-only',600)])
        self.assertEqual(calls[-1][2],'ALPHA\n')
        self.assertEqual((self.root/'shaders/alpha/body.metal').read_text(),'EDIT\n')

    def test_checker_identity_mismatch_is_operational_before_validation(self):
        worker=worker_module.Worker(self.config,self.job)
        for field,value in [('version','1.99.0'),('sha256','c'*64),('sourceCommit','c'*40),('repository','someone/Other'),('interfaceVersion',True)]:
            with self.subTest(field=field):
                (self.root/'shader_checker.lock.json').write_text(json.dumps(dict(CHECKER_PIN,**{field:value})))
                with self.assertRaisesRegex(worker_module.OperationalError,'invalid or unreadable' if field in ('repository','interfaceVersion') else 'Update Holodeck'):
                    worker.technical()
        (self.root/'shader_checker.lock.json').write_text(json.dumps(CHECKER_PIN))
        worker.require_checker()

    def test_well_formed_unsupported_locks_have_compatibility_diagnostics(self):
        worker=worker_module.Worker(self.config,self.job)
        for changes in ({'version':'2.0.0'},{'interfaceVersion':2}):
            (self.root/'shader_checker.lock.json').write_text(json.dumps(dict(CHECKER_PIN,**changes)))
            with self.assertRaisesRegex(worker_module.OperationalError,'Update Holodeck and the shader library together'):
                worker.require_checker()
        for changes in ({'version':'01.0.0'},{'interfaceVersion':True},{'version':'future'}):
            (self.root/'shader_checker.lock.json').write_text(json.dumps(dict(CHECKER_PIN,**changes)))
            with self.assertRaisesRegex(worker_module.OperationalError,'invalid or unreadable'):
                worker.require_checker()

    def test_checker_probe_supervision_faults_preserve_type_retryability_and_work(self):
        for information_probe in (False, True):
            for fault in (worker_module.SupervisionError('probe lifecycle fault'),
                          worker_module.SupervisionError('probe persistence fault', retryable=False),
                          worker_module.ProcessRecoveryError('probe has unresolved ownership')):
                with self.subTest(information_probe=information_probe, fault=str(fault)):
                    worker=worker_module.Worker(self.config,self.job)
                    worker.request={'id':'fixture'};worker.checkpoint={}
                    worker.perform=lambda:worker.require_checker()
                    work=self.job/'unpublished';work.write_bytes(b'\x00\xffKEEP\r\n')
                    saved_patch=self.job/'changes.patch';saved_patch.write_bytes(b'PATCH')
                    replies=([subprocess.CompletedProcess([],0,json.dumps(CHECKER_PIN),'')] if information_probe else [])+[fault]
                    output=io.StringIO()
                    with patch.object(worker_module,'Worker',return_value=worker),patch.object(worker_module,'run',side_effect=replies),patch.object(worker,'clean') as clean,patch.object(worker_module.os,'setsid'),patch.object(worker_module.signal,'signal'),patch.object(sys,'argv',[str(SCRIPT),'run',str(self.job/'probe-config.json'),str(self.job)]),contextlib.redirect_stdout(output):
                        (self.job/'probe-config.json').write_text('{}')
                        with self.assertRaises(SystemExit):worker_module.main()
                    event=json.loads(output.getvalue());clean.assert_not_called()
                    self.assertEqual(event['failureKind'],'supervision');self.assertEqual(event['retryable'],fault.retryable)
                    self.assertEqual(event['recoveryRequired'],isinstance(fault,worker_module.ProcessRecoveryError))
                    self.assertEqual(work.read_bytes(),b'\x00\xffKEEP\r\n');self.assertEqual(saved_patch.read_bytes(),b'PATCH')

    def test_checker_probe_timeouts_and_malformed_responses_have_specific_diagnostics(self):
        for fault,expected in [(subprocess.TimeoutExpired('native',30),'timed out after 30 seconds'),
                               (OSError('cannot launch'),'could not run'),
                               (subprocess.CompletedProcess([],0,'not JSON',''),'malformed JSON')]:
            worker=worker_module.Worker(self.config,self.job)
            with patch.object(worker_module,'run',side_effect=fault if isinstance(fault,Exception) else None,return_value=fault) as probe:
                with self.assertRaises(worker_module.OperationalError) as error:worker.require_checker()
                self.assertIn(expected,str(error.exception));self.assertNotIn('Update Holodeck',str(error.exception))
                self.assertEqual(probe.call_args.kwargs['timeout'],30)
        worker=worker_module.Worker(self.config,self.job)
        identity=subprocess.CompletedProcess([],0,json.dumps(CHECKER_PIN),'')
        with patch.object(worker_module,'run',side_effect=[identity,subprocess.TimeoutExpired('python',30)]) as probe:
            with self.assertRaisesRegex(worker_module.OperationalError,'Packaged checker information probe timed out'):worker.require_checker()
            self.assertEqual(probe.call_args.kwargs['timeout'],30)

    def test_managed_communicate_preserves_large_input_across_timeouts(self):
        env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job));payload='x'*2000000
        result=worker_module.managed_run([sys.executable,'-c','import sys,time;time.sleep(.7);print(len(sys.stdin.read()))'],self.root,env,5,payload)
        self.assertEqual(result.stdout.strip(),str(len(payload)))

    def test_registry_prunes_more_than_700_retired_identities(self):
        env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job))
        code="import os;exec('for _ in range(750):\\n p=os.fork()\\n if p==0:os._exit(0)\\n os.waitpid(p,0)');print(750)"
        with worker_module.ManagedChild([sys.executable,'-c',code],self.root,env) as child:
            output=b''.join(chunk for stream,chunk in child.output_chunks(timeout=30) if stream=='stdout').decode()
            self.assertEqual(output.strip(),'750')
            self.assertLess(child.registry.stat().st_size,1024)
            members=json.loads(child.registry.read_bytes())[0]['members']
            self.assertLessEqual(len(members),3)
            self.assertFalse([i for i in members if worker_module.process_identity(i['pid'])==i])
        self.assertFalse((self.job/'children.json').exists())

    def test_group_observation_timeout_is_operational_not_candidate_timeout(self):
        with patch.object(process_module,'_libproc',None), patch.object(worker_module.subprocess,'run',side_effect=subprocess.TimeoutExpired('ps',2)):
            with self.assertRaises(worker_module.ProcessObservationError):worker_module.group_members(99999)

    def test_native_group_enumeration_grows_buffers_and_reports_errors(self):
        class Native:
            def __init__(self):self.sizes=[]
            def proc_listpids(self,kind,pid,data,size):
                self.sizes.append(size)
                if len(self.sizes)==1:return size
                process_module.ctypes.memmove(data,struct.pack('=i',os.getpid()),4)
                return 4
        native=Native();identity=worker_module.process_identity(os.getpid())
        with patch.object(process_module,'_libproc',native), patch.object(process_module,'process_identity',return_value=identity):
            result=worker_module.group_members(os.getpgrp())
        self.assertEqual(native.sizes,[4096,8192]);self.assertEqual(result[0]['pid'],os.getpid())
        def failure(*args):process_module.ctypes.set_errno(5);return 0
        native.proc_listpids=failure
        with patch.object(process_module,'_libproc',native):
            with self.assertRaises(worker_module.ProcessObservationError):worker_module.group_members(123)
        native.proc_listpids=lambda kind,pid,data,size:size
        with patch.object(process_module,'_libproc',native):
            with self.assertRaisesRegex(worker_module.ProcessObservationError,'capacity'):worker_module.group_members(123)

    def test_quarantine_uses_bounded_names_for_long_components(self):
        worker=worker_module.Worker(self.config,self.job);name='x'*240
        target=self.base/'preserved';target.write_text('outside')
        (self.root/name).symlink_to(target)
        worker.quarantine_obstructions([name])
        directory=worker.gitdir/'holodeck-recovery'/self.job.name
        record=next(directory.glob('*.json'))
        self.assertEqual(json.loads(record.read_text())['originalPath'],name)
        self.assertLess(len(record.name),64);self.assertEqual(target.read_text(),'outside')

    def test_quarantine_metadata_failure_leaves_original_in_place(self):
        worker=worker_module.Worker(self.config,self.job)
        target=self.base/'retained';target.write_bytes(b'original bytes')
        obstruction=self.root/'obstruction';obstruction.symlink_to(target)
        with patch.object(worker_module,'write',side_effect=OSError('metadata unavailable')):
            with self.assertRaisesRegex(OSError,'metadata unavailable'):
                worker.quarantine_obstructions(['obstruction'])
        self.assertTrue(obstruction.is_symlink());self.assertEqual(target.read_bytes(),b'original bytes')
        self.assertEqual(list((worker.gitdir/'holodeck-recovery'/self.job.name).iterdir()),[])

    def test_quarantine_rename_failure_retains_original_path_record(self):
        worker=worker_module.Worker(self.config,self.job)
        target=self.base/'retained';target.write_bytes(b'original bytes')
        obstruction=self.root/'obstruction';obstruction.symlink_to(target)
        with patch.object(worker_module.os,'rename',side_effect=OSError('rename unavailable')):
            with self.assertRaisesRegex(worker_module.OperationalError,'rename unavailable'):
                worker.quarantine_obstructions(['obstruction'])
        self.assertTrue(obstruction.is_symlink())
        records=list((worker.gitdir/'holodeck-recovery'/self.job.name).glob('*.json'))
        self.assertEqual(len(records),1);self.assertEqual(json.loads(records[0].read_bytes())['originalPath'],'obstruction')

    def test_late_fork_during_termination_is_adopted_by_retained_supervisor(self):
        env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job));marker=self.base/'late-child'
        code="""import signal,subprocess,sys,time
from pathlib import Path
def stop(*args):
 child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
 Path(sys.argv[1]).write_text(str(child.pid))
 raise SystemExit(0)
signal.signal(signal.SIGTERM,stop)
sys.stdin.read();print('ready',flush=True)
time.sleep(60)
"""
        try:
            with worker_module.ManagedChild([sys.executable,'-c',code,str(marker)],self.root,env,stdin=True,text=False) as child:
                lines=child.lines('prompt');self.assertEqual(next(lines),'ready')
            self.assertFalse((self.job/'children.json').exists())
            self.assertFalse((self.job/'supervision.json').exists())
            self.assertIsNone(worker_module.process_identity(int(marker.read_text())))
        finally:
            if marker.exists():
                identity=worker_module.process_identity(int(marker.read_text()))
                if identity and worker_module.process_identity(identity['pid'])==identity:os.kill(identity['pid'],signal.SIGKILL)

    def test_live_registry_overflow_preserves_previous_evidence(self):
        registry=self.job/'children.json';original=b'[]';registry.write_bytes(original)
        identities=[{'pid':100000+i,'seconds':1792260000,'microseconds':123456} for i in range(1500)]
        with self.assertRaisesRegex(worker_module.ProcessRecoveryError,'64 KiB'):
            worker_module.save_registry(registry,[{'leader':identities[0],'members':identities}])
        self.assertEqual(registry.read_bytes(),original)

    def test_streaming_child_is_registered_and_sampled_while_output_is_idle(self):
        env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job));marker=self.base/'descendant'
        code="import subprocess,sys,time;from pathlib import Path;sys.stdin.read();p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)']);Path(sys.argv[1]).write_text(str(p.pid));time.sleep(.6);print('done',flush=True)"
        with worker_module.ManagedChild([sys.executable,'-c',code,str(marker)],self.root,env,stdin=True,text=False) as child:
            self.assertTrue(child.registry.exists())
            self.assertEqual(list(child.lines('prompt')),['done'])
        self.assertIsNone(worker_module.process_identity(int(marker.read_text())))
        self.assertFalse((self.job/'children.json').exists())

    def supervisor_fixture(self, injected):
        script=self.base/('supervisor-'+str(uuid.uuid4())+'.py')
        script.write_text("import importlib.util,sys\nsys.dont_write_bytecode=True\n"+"spec=importlib.util.spec_from_file_location('w',"+repr(str(PROCESS_SCRIPT))+");w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)\n"+injected+"\nsys.exit(w.supervise(int(sys.argv[2])))\n")
        return script

    def test_supervision_deadlines_share_one_clock_across_processes(self):
        before=worker_module.process_clock()
        code="import runpy,sys;w=runpy.run_path(sys.argv[1]);print(w['process_clock']())"
        observed=float(subprocess.check_output([sys.executable,'-I','-c',code,str(SCRIPT)],text=True))
        after=worker_module.process_clock()
        self.assertLessEqual(before,observed);self.assertLessEqual(observed,after)
        child=worker_module.ManagedChild.__new__(worker_module.ManagedChild)
        child.status=dict(worker_module.new_status({'pid':100,'seconds':1,'microseconds':0},str(uuid.uuid4())),termination=worker_module.Termination().record())
        self.assertGreater(child.drain_deadline(),after)
        self.assertLessEqual(child.drain_deadline(),worker_module.process_clock()+5)

    def test_successful_exit_with_final_unsampled_helper_is_successful(self):
        marker=self.base/'last-helper';env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job))
        code="import subprocess,sys;from pathlib import Path;p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)']);Path(sys.argv[1]).write_text(str(p.pid));print('success')"
        result=worker_module.run([sys.executable,'-c',code,str(marker)],self.root,env,timeout=5)
        self.assertEqual(result.returncode,0);self.assertIn('success',result.stdout)
        self.assertIsNone(worker_module.process_identity(int(marker.read_text())))
        self.assertFalse((self.job/'supervision.json').exists())

    def test_capacity_failure_still_terminates_every_verified_helper(self):
        script=self.supervisor_fixture("real=w.save_registry\ndef save(file,entries):\n if any(len(e['members'])>2 for e in entries):raise w.ProcessRecoveryError('Injected 64 KiB capacity')\n return real(file,entries)\nw.save_registry=save")
        marker=self.base/'capacity-helper';env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job))
        code="import subprocess,sys,time;from pathlib import Path;p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)']);Path(sys.argv[1]).write_text(str(p.pid));time.sleep(60)"
        with self.assertRaisesRegex(worker_module.OperationalError,'64 KiB capacity'):
            with worker_module.ManagedChild([sys.executable,'-c',code,str(marker)],self.root,env,supervisor_script=script) as child:
                list(child.output_chunks(timeout=8))
        self.assertIsNone(worker_module.process_identity(int(marker.read_text())))
        self.assertIsNone(worker_module.process_identity(child.identity['pid']))

    def test_transient_native_observation_failures_retry_without_failing_command(self):
        script=self.supervisor_fixture("real=w.group_members\ncalls=0\ndef observe(pid):\n global calls\n calls+=1\n if calls<=2:raise w.ProcessObservationError('Transient enumeration failure')\n return real(pid)\nw.group_members=observe")
        env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job))
        with worker_module.ManagedChild([sys.executable,'-c','import time;time.sleep(.8);print(42)'],self.root,env,supervisor_script=script) as child:
            output=b''.join(chunk for stream,chunk in child.output_chunks(timeout=5) if stream=='stdout').decode()
            self.assertEqual(output.strip(),'42')
        self.assertFalse((self.job/'supervision.json').exists())

    def test_control_channel_closure_drains_command_and_helpers(self):
        marker=self.base/'control-helper';env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job))
        code="import subprocess,sys,time;from pathlib import Path;p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)']);Path(sys.argv[1]).write_text(str(p.pid));print('ready',flush=True);time.sleep(60)"
        with self.assertRaises(worker_module.OperationalError) as failure:
            with worker_module.ManagedChild([sys.executable,'-c',code,str(marker)],self.root,env,stdin=True,text=False) as child:
                self.assertEqual(next(child.lines('prompt')),'ready')
                child.control.close();child.control=None
                child.process.wait(timeout=8)
        self.assertNotIsInstance(failure.exception,worker_module.ProcessRecoveryError)
        self.assertIsNone(worker_module.process_identity(int(marker.read_text())))
        self.assertFalse((self.job/'supervision.json').exists())

    def test_supervisor_crash_stops_registered_command_and_retains_unknown_helper(self):
        marker=self.base/'crash-helper';env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job))
        code="import subprocess,sys,time;from pathlib import Path;p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);Path(sys.argv[1]).write_text(str(p.pid));print('ready',flush=True);time.sleep(60)"
        try:
            with self.assertRaises(worker_module.ProcessRecoveryError):
                with worker_module.ManagedChild([sys.executable,'-c',code,str(marker)],self.root,env,stdin=True,text=False) as child:
                    self.assertEqual(next(child.lines('prompt')),'ready')
                    self.assertIsNotNone(child.status.get('command'))
                    os.kill(child.identity['pid'],signal.SIGKILL);child.process.wait(timeout=2)
            self.assertIsNone(worker_module.process_identity(child.status['command']['pid']))
            self.assertTrue((self.job/'children.json').exists())
        finally:
            if marker.exists():
                identity=worker_module.process_identity(int(marker.read_text()))
                if identity and worker_module.process_identity(identity['pid'])==identity:os.kill(identity['pid'],signal.SIGKILL)

    def test_persistent_observation_failure_is_operational_and_retains_evidence(self):
        script=self.supervisor_fixture("def observe(pid):raise w.ProcessObservationError('Persistent enumeration failure')\nw.group_members=observe")
        env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job))
        with self.assertRaises(worker_module.ProcessRecoveryError):
            with worker_module.ManagedChild([sys.executable,'-c','import time;time.sleep(60)'],self.root,env,supervisor_script=script) as child:
                list(child.output_chunks(timeout=15))
        self.assertIsNone(worker_module.process_identity(child.status['command']['pid']))
        self.assertTrue((self.job/'children.json').exists())
        self.assertTrue(worker_module.read_supervision(self.job)['recoveryRequired'])

    def test_external_pipe_holder_is_recovery_not_candidate_failure(self):
        worker=worker_module.Worker(self.config,self.job);marker=self.base/'escaped-holder'
        code="import subprocess,sys;from pathlib import Path;p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'],start_new_session=True,stdin=subprocess.DEVNULL);Path(sys.argv[1]).write_text(str(p.pid))"
        worker.require_checker=lambda:None
        try:
            with self.assertRaises(worker_module.ProcessRecoveryError):
                worker.technical(commands=[[sys.executable,'-c',code,str(marker)]])
            state=worker_module.read_supervision(self.job)
            self.assertEqual(state['commandReturnCode'],0);self.assertEqual(state['failureKind'],'pipeDrain')
            with self.assertRaises(worker_module.ProcessDrainError):worker_module.terminate_registered(self.job)
        finally:
            if marker.exists():
                identity=worker_module.process_identity(int(marker.read_text()))
                if identity and worker_module.process_identity(identity['pid'])==identity:os.kill(identity['pid'],signal.SIGKILL)

    def test_registry_comparison_rejects_links_and_fifos_without_blocking(self):
        registry=self.job/'children.json';target=self.base/'registry-target';target.write_bytes(b'[]')
        for kind in ('symlink','fifo'):
            if kind=='symlink':registry.symlink_to(target)
            else:os.mkfifo(registry)
            started=time.monotonic()
            with self.assertRaises(worker_module.ProcessRecoveryError):worker_module.save_registry(registry,[])
            self.assertLess(time.monotonic()-started,1);registry.unlink()
        self.assertEqual(target.read_bytes(),b'[]')

    def test_validation_timeout_terminates_descendants_and_removes_registry(self):
        worker=worker_module.Worker(self.config,self.job)
        child_pid=self.base/'probe-pid'
        script='import subprocess,sys,time;from pathlib import Path;p=subprocess.Popen([sys.executable,"-c","import time;time.sleep(60)"]);Path(sys.argv[1]).write_text(str(p.pid));time.sleep(60)'
        with self.assertRaises(subprocess.TimeoutExpired):
            worker_module.run([sys.executable,'-c',script,str(child_pid)],self.root,worker.env,timeout=.5)
        self.assertIsNone(worker_module.process_identity(int(child_pid.read_text())))
        self.assertFalse((self.job/'children.json').exists())

    def test_unrecorded_descendant_can_settle_without_permanent_recovery_failure(self):
        gate=self.base/'leader-exit';pid_file=self.base/'settling-child'
        code="import subprocess,sys,time;from pathlib import Path;p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(.4)'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);Path(sys.argv[2]).write_text(str(p.pid));exec('while not Path(sys.argv[1]).exists(): time.sleep(.005)')"
        parent=subprocess.Popen([sys.executable,'-c',code,str(gate),str(pid_file)],start_new_session=True)
        try:
            deadline=time.monotonic()+3
            while not pid_file.exists():
                self.assertLess(time.monotonic(),deadline);time.sleep(.005)
            birth=worker_module.process_identity(parent.pid)
            worker_module.write(self.job/'children.json',[{'leader':birth,'members':[birth]}])
            gate.touch();parent.wait(timeout=2)
            started=time.monotonic();worker_module.terminate_registered(self.job)
            self.assertLess(time.monotonic()-started,2)
            self.assertIsNone(worker_module.process_identity(int(pid_file.read_text())))
            self.assertFalse((self.job/'children.json').exists())
        finally:
            if parent.poll() is None:parent.kill();parent.wait(timeout=2)

    def test_repeated_signals_do_not_interrupt_registered_cleanup(self):
        bootstrap="""import importlib.util,subprocess,sys,time
from pathlib import Path
spec=importlib.util.spec_from_file_location('worker',sys.argv[1]);w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
class ProbeWorker:
 request=None
 def __init__(self,config,directory):
  child=subprocess.Popen([sys.executable,'-u','-c',"import signal,time;signal.signal(signal.SIGTERM,signal.SIG_IGN);print('ready',flush=True);time.sleep(60)"],start_new_session=True,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
  child.stdout.readline();birth=w.process_identity(child.pid);job=Path(directory);w.write(job/'children.json',[{'leader':birth,'members':[birth]}]);(job/'ready').touch()
 def perform(self):time.sleep(60)
w.Worker=ProbeWorker
sys.argv=[sys.argv[1],'run',sys.argv[2],sys.argv[3]]
w.main()
"""
        process=subprocess.Popen([sys.executable,'-I','-c',bootstrap,str(SCRIPT),str(self.config_path),str(self.job)],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        birth=None
        try:
            deadline=time.monotonic()+3
            while not (self.job/'ready').exists():
                self.assertLess(time.monotonic(),deadline);time.sleep(.005)
            registry=self.job/'children.json';birth=json.loads(registry.read_text())[0]['leader'];stamp=registry.stat().st_mtime_ns
            process.send_signal(signal.SIGTERM)
            while registry.stat().st_mtime_ns==stamp:
                self.assertLess(time.monotonic(),deadline);time.sleep(.001)
            process.send_signal(signal.SIGTERM);process.send_signal(signal.SIGINT)
            out,err=process.communicate(timeout=11)
            self.assertEqual(process.returncode,130,err)
            self.assertNotIn('Traceback',err)
            self.assertIsNone(worker_module.process_identity(birth['pid']))
            self.assertFalse(registry.exists())
        finally:
            if process.poll() is None:process.kill();process.wait(timeout=2)
            if birth and worker_module.process_identity(birth['pid'])==birth:os.kill(birth['pid'],signal.SIGKILL)

    def test_process_registry_rejects_special_files_and_malformed_identities(self):
        registry=self.job/'children.json'
        for value in ('fifo','{}','[{"leader":{"pid":1},"members":[]}]'):
            if value=='fifo':os.mkfifo(registry)
            else:registry.write_text(value)
            started=time.monotonic()
            with self.assertRaises(worker_module.ProcessRecoveryError):worker_module.terminate_registered(self.job)
            self.assertLess(time.monotonic()-started,1)
            registry.unlink()


class ProcessSettlementTests(unittest.TestCase):
    def setUp(self):
        self.temporary=tempfile.TemporaryDirectory();self.addCleanup(self.temporary.cleanup)
        self.job=Path(self.temporary.name);self.env=dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.job))

    def supervisor_fixture(self, injected):
        script=self.job/'supervisor-fixture.py'
        script.write_text("import importlib.util,sys\nsys.dont_write_bytecode=True\nspec=importlib.util.spec_from_file_location('w',"+repr(str(PROCESS_SCRIPT))+");w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)\n"+injected+"\nsys.exit(w.supervise(int(sys.argv[2])))\n")
        return script

    def test_unverified_supervisor_birth_aborts_without_executing_or_signalling(self):
        marker=self.job/'executed'
        child=worker_module.ManagedChild([sys.executable,'-c','from pathlib import Path;import sys;Path(sys.argv[1]).touch()',str(marker)],self.job,self.env)
        with patch.object(process_module,'process_identity',return_value=None),patch.object(process_module.os,'kill') as kill:
            with self.assertRaisesRegex(worker_module.OperationalError,'before command execution') as failure:child.__enter__()
        self.assertNotIsInstance(failure.exception,worker_module.ProcessRecoveryError);kill.assert_not_called()
        self.assertIsNotNone(child.process.poll());self.assertFalse(marker.exists())
        self.assertFalse((self.job/'children.json').exists());self.assertFalse((self.job/'supervision.json').exists())

        child=worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env)
        with patch.object(process_module,'process_identity',return_value=None),patch.object(process_module,'retire_evidence',side_effect=PermissionError('startup evidence persistence denied')):
            with self.assertRaises(worker_module.SupervisionError) as failure:child.__enter__()
        self.assertFalse(failure.exception.retryable)
        self.assertIsNotNone(child.process.poll());self.assertFalse(marker.exists())

    def test_startup_returns_when_ready_while_command_waits_for_parent_input(self):
        child=worker_module.ManagedChild([sys.executable,'-c','import sys;print(len(sys.stdin.read()),flush=True)'],self.job,self.env,stdin=True,text=False)
        entered=threading.Event();expired=[]
        def backstop():
            if not entered.wait(3):expired.append(True);child.stop()
        watcher=threading.Thread(target=backstop,daemon=True);watcher.start()
        try:
            with child:
                entered.set();self.assertIsNone(child.command_returncode)
                self.assertEqual(list(child.lines('input')),['5'])
        finally:entered.set();watcher.join(timeout=5)
        self.assertFalse(expired,'Startup waited after receiving running status')

    def test_stop_before_launch_wakes_startup_and_records_terminal_cancellation(self):
        ready=self.job/'ready'
        script=self.supervisor_fixture("real=w.signal.signal\ndef install(sig,handler):\n result=real(sig,handler)\n if sig==w.signal.SIGINT:w.Path("+repr(str(ready))+").touch()\n return result\nw.signal.signal=install")
        parent,control=socket.socketpair();self.addCleanup(parent.close)
        process=subprocess.Popen([sys.executable,'-I',str(script),'_supervise',str(control.fileno())],env=self.env,pass_fds=(control.fileno(),),start_new_session=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        control.close()
        try:
            deadline=time.monotonic()+5
            while not ready.exists():
                self.assertLess(time.monotonic(),deadline);time.sleep(.005)
            process.send_signal(signal.SIGTERM)
            out,err=process.communicate(timeout=5)
            self.assertEqual(process.returncode,130,err)
            status=worker_module.read_supervision(self.job)
            self.assertEqual(status['state'],'cancelled');self.assertIsNone(status['command'])
            worker_module.terminate_registered(self.job)
            self.assertFalse((self.job/'supervision.json').exists())
        finally:
            if process.poll() is None:process.kill();process.wait(timeout=2)

    def test_registration_directory_sync_failure_never_releases_command(self):
        marker=self.job/'executed'
        script=self.supervisor_fixture("real=w.os.fsync\ncalls=0\ndef sync(fd):\n global calls\n calls+=1\n if calls==3:raise PermissionError('registration directory sync denied')\n return real(fd)\nw.os.fsync=sync")
        with self.assertRaisesRegex(worker_module.OperationalError,'registration directory sync denied'):
            with worker_module.ManagedChild([sys.executable,'-c','from pathlib import Path;import sys;Path(sys.argv[1]).touch()',str(marker)],self.job,self.env,supervisor_script=script) as child:
                list(child.output_chunks(timeout=5))
        self.assertFalse(marker.exists());self.assertFalse((self.job/'children.json').exists())

    def test_healthy_launch_has_bounded_durable_writes(self):
        counts=self.job/'counts.json'
        script=self.supervisor_fixture("counts={'sync':0,'write':0}\nreal_sync=w.os.fsync;real_replace=w.os.replace;real_supervise=w.supervise\ndef sync(fd):\n counts['sync']+=1\n return real_sync(fd)\ndef replace(*a,**k):\n counts['write']+=1\n return real_replace(*a,**k)\ndef supervise(fd):\n try:return real_supervise(fd)\n finally:w.Path("+repr(str(counts))+").write_text(w.json.dumps(counts))\nw.os.fsync=sync;w.os.replace=replace;w.supervise=supervise")
        syncs=[];writes=[];real_sync=process_module.os.fsync;real_replace=process_module.os.replace
        def sync(fd):syncs.append(fd);return real_sync(fd)
        def replace(*a,**k):writes.append(a);return real_replace(*a,**k)
        with patch.object(process_module.os,'fsync',side_effect=sync),patch.object(process_module.os,'replace',side_effect=replace):
            with worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env,supervisor_script=script) as child:list(child.output_chunks(timeout=5))
        owned=json.loads(counts.read_text())
        self.assertLessEqual(len(syncs)+owned['sync'],10)
        self.assertLessEqual(len(writes)+owned['write'],5)

    def test_settlement_requires_observation_after_persistence_and_signalling(self):
        anchor={'pid':100,'seconds':1,'microseconds':0};old=dict(anchor,pid=101);late=dict(anchor,pid=102)
        live={100:anchor,101:old};clock=[0.];saves=[0]
        def persist(*_):
            saves[0]+=1
            if saves[0]==1:live.pop(101);live[102]=late
        def kill(pid,sig):
            if pid!=101:live.pop(pid,None)
        with patch.object(process_module,'process_identity',side_effect=lambda pid:live.get(pid)), \
             patch.object(process_module,'group_members',side_effect=lambda _:list(live.values())), \
             patch.object(process_module,'save_registry',side_effect=persist), \
             patch.object(process_module,'process_clock',side_effect=lambda:clock[0]), \
             patch.object(worker_module.os,'kill',side_effect=kill):
            engine=worker_module.Settlement(self.job,[{'leader':anchor,'members':[anchor,old]}],anchor)
            engine.termination.begin()
            self.assertFalse(engine.step());self.assertIn(late,engine.identities)
            clock[0]=.25
            self.assertTrue(engine.step());self.assertEqual(live,{100:anchor})

    def test_clock_excludes_sleep_and_legacy_deadlines_are_not_compared(self):
        with patch.object(worker_module.time,'clock_gettime',return_value=7.) as clock:
            self.assertEqual(worker_module.process_clock(),7.)
            clock.assert_called_once_with(worker_module.time.CLOCK_UPTIME_RAW if sys.platform=='darwin' else worker_module.time.CLOCK_MONOTONIC)
        if sys.platform=='darwin':
            readings={process_module.time.CLOCK_UPTIME_RAW:100.,process_module.time.CLOCK_MONOTONIC:100.}
            with patch.object(process_module.time,'clock_gettime',side_effect=lambda clock:readings[clock]):
                termination=worker_module.Termination();termination.begin()
                readings[process_module.time.CLOCK_MONOTONIC]+=3600 # Simulated system sleep.
                self.assertFalse(termination.expired);self.assertEqual(termination.started,100.)
                readings[process_module.time.CLOCK_UPTIME_RAW]+=10
                self.assertTrue(termination.expired)
        self.assertIsNone(worker_module.status_deadline({'formatVersion':1,'deadline':999999}))
        self.assertIsNone(worker_module.status_deadline({'formatVersion':2,'clock':'other','deadline':999999}))
        with patch.object(process_module,'process_clock',return_value=89.):budget=worker_module.Termination().record()
        with patch.object(process_module,'process_clock',return_value=100.):
            termination=worker_module.Termination(budget=budget)
            termination.begin();self.assertEqual(termination.deadline,99.);self.assertTrue(termination.expired)

    def test_terminal_status_survives_control_channel_reset(self):
        anchor={'pid':100,'seconds':1,'microseconds':0}
        for failure in (None,'Original terminal failure'):
            child=worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env)
            child.identity=anchor;child.status=worker_module.new_status(anchor,str(uuid.uuid4()))
            terminal=dict(child.status,revision=2,state='failed' if failure else 'settled',failure=failure,recoveryRequired=False,
                          commandReturnCode=0,processesSettled=True,pipeDrainComplete=True)
            class Control:
                sent=False
                def recv(self,size):
                    if not self.sent:self.sent=True;return json.dumps(terminal).encode()+b'\n'
                    raise ConnectionResetError('closed after terminal status')
            child.control=Control();child.sample()
            self.assertEqual(child.command_returncode,0);self.assertEqual(child.cleanup_errors,[])
            if failure:
                with self.assertRaisesRegex(worker_module.OperationalError,failure):child.check_status()
            else:child.check_status()

    def test_old_disk_status_cannot_replace_terminal_channel_status(self):
        anchor={'pid':100,'seconds':1,'microseconds':0}
        child=worker_module.ManagedChild.__new__(worker_module.ManagedChild);child.identity=anchor
        child.status=dict(worker_module.new_status(anchor,str(uuid.uuid4())),revision=5,state='failed',failure='Original terminal failure')
        child.accept_status(dict(child.status,revision=4,state='draining',failure=None))
        self.assertEqual(child.status['failure'],'Original terminal failure')
        with self.assertRaises(worker_module.ProcessRecoveryError):child.accept_status(dict(child.status,sessionID=str(uuid.uuid4()),revision=6))

    def test_write_and_signal_failures_do_not_skip_other_verified_processes(self):
        anchor={'pid':100,'seconds':1,'microseconds':0};a=dict(anchor,pid=101);b=dict(anchor,pid=102)
        live={100:anchor,101:a,102:b};sent=[]
        def kill(pid,sig):
            sent.append(pid)
            if pid==101:raise PermissionError('signal denied')
            live.pop(pid,None)
        with patch.object(process_module,'process_identity',side_effect=lambda pid:live.get(pid)), \
             patch.object(process_module,'group_members',side_effect=lambda _:list(live.values())), \
             patch.object(process_module,'save_registry',side_effect=PermissionError('registry denied')), \
             patch.object(worker_module.os,'kill',side_effect=kill):
            engine=worker_module.Settlement(self.job,[{'leader':anchor,'members':[anchor,a,b]}],anchor)
            engine.termination.begin();self.assertFalse(engine.step())
            self.assertIn(101,sent);self.assertIn(102,sent)
            self.assertIn('signal denied',engine.failure);self.assertIn('registry denied',engine.failure)
            self.assertFalse(engine.retryable)

    def test_known_only_supervisor_crash_settles_without_false_recovery(self):
        child=worker_module.ManagedChild([sys.executable,'-u','-c',"import time;print('ready',flush=True);time.sleep(60)"],self.job,self.env,text=False)
        with self.assertRaises(worker_module.OperationalError) as failure:
            with child:
                self.assertEqual(next(child.lines('')),'ready')
                os.kill(child.identity['pid'],signal.SIGKILL);child.process.wait(timeout=2)
        self.assertNotIsInstance(failure.exception,worker_module.ProcessRecoveryError)
        self.assertIn('outcome is unknown',str(failure.exception))
        self.assertIsNone(worker_module.process_identity(child.status['command']['pid']))
        self.assertFalse((self.job/'children.json').exists());self.assertFalse((self.job/'supervision.json').exists())

    def test_terminal_persistence_failure_keeps_newer_channel_diagnostic(self):
        script=self.supervisor_fixture("real=w.save_process_json\ndef save(file,value):\n if isinstance(value,dict) and value.get('state')=='settled':raise PermissionError('terminal persistence denied')\n return real(file,value)\nw.save_process_json=save")
        with self.assertRaisesRegex(worker_module.OperationalError,'terminal persistence denied') as failure:
            with worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env,supervisor_script=script) as child:
                list(child.output_chunks(timeout=5))
        self.assertNotIsInstance(failure.exception,worker_module.ProcessRecoveryError)
        self.assertFalse(failure.exception.retryable)
        self.assertFalse((self.job/'children.json').exists())

    def test_prelaunch_control_eof_writes_terminal_status_without_command(self):
        parent,control=socket.socketpair();self.addCleanup(parent.close)
        session=str(uuid.uuid4())
        process=subprocess.Popen([sys.executable,'-I',str(SCRIPT),'_supervise',str(control.fileno())],env=dict(self.env,HOLODECK_SUPERVISION_SESSION=session),pass_fds=(control.fileno(),),start_new_session=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        control.close();parent.shutdown(socket.SHUT_WR)
        out,err=process.communicate(timeout=5)
        self.assertEqual(process.returncode,130,err)
        status=worker_module.read_supervision(self.job)
        self.assertEqual(status['state'],'cancelled');self.assertIsNone(status['commandReturnCode'])
        self.assertTrue(status['pipeDrainComplete']);self.assertTrue(status['processesSettled'])

    def test_interruption_cleanup_errors_emit_structured_failure(self):
        config=self.job/'config.json';config.write_text('{}')
        for kind in ('OperationalError','PermissionError'):
            code="import importlib.util,sys\nsys.dont_write_bytecode=True\nspec=importlib.util.spec_from_file_location('w',sys.argv[1]);w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)\nclass Probe:\n def __init__(self,*a):raise w.WorkerInterrupted()\nw.Worker=Probe\ndef cleanup(*a,**kwargs):raise "+('w.' if kind=='OperationalError' else '')+kind+"('injected cleanup failure')\nw.terminate_registered=cleanup\nsys.argv=[sys.argv[1],'run',sys.argv[2],sys.argv[3]]\nw.main()"
            result=subprocess.run([sys.executable,'-I','-c',code,str(SCRIPT),str(config),str(self.job)],capture_output=True,text=True,timeout=5)
            self.assertEqual(result.returncode,1);self.assertNotIn('Traceback',result.stderr)
            event=json.loads(result.stdout);self.assertEqual(event['event'],'failure');self.assertIn('injected cleanup failure',event['message'])

    def test_failed_pipe_failure_write_preserves_pending_barrier(self):
        script=self.supervisor_fixture("real=w.save_process_json\ndef save(file,value):\n if isinstance(value,dict) and value.get('failureKind')=='pipeDrain':raise PermissionError('pipe evidence denied')\n return real(file,value)\nw.save_process_json=save")
        marker=self.job/'escaped'
        code="import subprocess,sys;from pathlib import Path;p=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'],start_new_session=True,stdin=subprocess.DEVNULL);Path(sys.argv[1]).write_text(str(p.pid))"
        try:
            with self.assertRaises(worker_module.ProcessRecoveryError):
                with worker_module.ManagedChild([sys.executable,'-c',code,str(marker)],self.job,self.env,supervisor_script=script) as child:list(child.output_chunks(timeout=15))
            self.assertTrue((self.job/'children.json').exists())
            self.assertFalse(worker_module.read_supervision(self.job)['pipeDrainComplete'])
            with self.assertRaises(worker_module.ProcessRecoveryError):worker_module.terminate_registered(self.job)
        finally:
            if marker.exists():
                identity=worker_module.process_identity(int(marker.read_text()))
                if identity and worker_module.process_identity(identity['pid'])==identity:os.kill(identity['pid'],signal.SIGKILL)

    def test_missing_registry_fallback_settles_known_command_with_closed_pipes(self):
        marker=self.job/'closed-pipes'
        code="import os,sys,time;from pathlib import Path;os.close(1);os.close(2);Path(sys.argv[1]).touch();time.sleep(60)"
        child=worker_module.ManagedChild([sys.executable,'-c',code,str(marker)],self.job,self.env)
        identity=None
        try:
            with self.assertRaises(worker_module.OperationalError) as failure:
                with child:
                    identity=child.status['command'];deadline=time.monotonic()+5
                    while not marker.exists():
                        self.assertLess(time.monotonic(),deadline);time.sleep(.005)
                    os.kill(child.identity['pid'],signal.SIGKILL);child.process.wait(timeout=2)
                    child.registry.unlink()
                    list(child.output_chunks(timeout=5))
            self.assertNotIsInstance(failure.exception,worker_module.ProcessRecoveryError)
            self.assertIsNone(worker_module.process_identity(identity['pid']))
            self.assertTrue(child.status['processesSettled']);self.assertFalse(child.registry.exists())
        finally:
            if identity and worker_module.process_identity(identity['pid'])==identity:os.kill(identity['pid'],signal.SIGKILL)

    def test_terminal_fallback_retries_transient_group_observation(self):
        real=process_module.group_members;calls=[]
        def observe(pid):
            calls.append(pid)
            if len(calls)<=2:raise worker_module.ProcessObservationError('Transient terminal enumeration')
            return real(pid)
        with patch.object(process_module,'group_members',side_effect=observe):
            with worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env) as child:
                list(child.output_chunks(timeout=5))
        self.assertGreaterEqual(len(calls),3)
        self.assertEqual(child.command_returncode,0);self.assertFalse(child.registry.exists())

    def test_startup_cancellation_preserves_base_exception_identity(self):
        for kind in (KeyboardInterrupt,worker_module.WorkerInterrupted):
            interruption=kind('startup interruption')
            with patch.object(process_module,'process_identity',side_effect=interruption),patch.object(process_module.os,'kill') as kill:
                with self.assertRaises(kind) as failure:
                    with worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env):pass
            self.assertIs(failure.exception,interruption);kill.assert_not_called()
            self.assertFalse((self.job/'supervision.json').exists())

    def test_context_cleanup_failure_preserves_worker_interruption(self):
        child=worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env)
        interruption=worker_module.WorkerInterrupted('cancelled')
        class Process:
            def poll(self):return 0
        child.process=Process()
        with patch.object(child,'output_chunks',side_effect=worker_module.ProcessRecoveryError('settlement uncertain')),patch.object(child,'close_pipes'):
            self.assertFalse(child.__exit__(type(interruption),interruption,None))
        self.assertEqual(interruption.cleanup_errors,['settlement uncertain'])
        self.assertTrue(interruption.recovery_required)

    def test_budget_handoff_exhaustion_and_new_recovery_are_distinct(self):
        with patch.object(process_module,'process_clock',return_value=100.):
            original=worker_module.Termination();record=original.record()
        status=dict(worker_module.new_status({'pid':100,'seconds':1,'microseconds':0},str(uuid.uuid4())),termination=record)
        with patch.object(process_module,'process_clock',return_value=106.):
            inherited=worker_module.Termination(budget=worker_module.status_budget(status));inherited.begin()
            self.assertEqual(inherited.deadline,110.);self.assertEqual(inherited.started,100.)
            self.assertEqual(inherited.record()['attemptID'],record['attemptID'])
        with patch.object(process_module,'process_clock',return_value=111.):
            inherited=worker_module.Termination(budget=worker_module.status_budget(status));inherited.begin()
            self.assertTrue(inherited.expired)
            with patch.object(process_module.os,'kill') as kill:inherited.signal([{'pid':100,'seconds':1,'microseconds':0}])
            kill.assert_not_called()
            fresh=worker_module.Termination();fresh.begin()
            self.assertEqual(fresh.deadline,121.);self.assertNotEqual(fresh.record()['attemptID'],record['attemptID'])

    def test_budget_reboot_unavailable_boot_and_nonfinite_records(self):
        anchor={'pid':100,'seconds':1,'microseconds':0}
        with patch.object(process_module,'process_clock',return_value=100000.):record=worker_module.Termination().record()
        status=dict(worker_module.new_status(anchor,str(uuid.uuid4())),termination=record)
        for boot in (None,str(uuid.uuid4())):
            with patch.object(process_module,'boot_identity',return_value=boot),patch.object(process_module,'process_clock',return_value=1.):
                self.assertIsNone(worker_module.status_budget(status))
                termination=worker_module.Termination(budget=record);termination.begin();self.assertEqual(termination.deadline,11.)
        with patch.object(process_module,'process_clock',return_value=1.):
            self.assertIsNone(worker_module.status_budget(status))
            termination=worker_module.Termination(budget=record);termination.begin();self.assertEqual(termination.deadline,11.)
        for value in (float('inf'),float('-inf'),float('nan'),True,10**1000):
            status['termination']=dict(record,deadline=value)
            self.assertFalse(worker_module.valid_budget(status['termination']))
            (self.job/'supervision.json').write_text(json.dumps(status))
            with self.assertRaises(worker_module.ProcessRecoveryError):worker_module.read_supervision(self.job)
        for version in (1,2):
            self.assertIsNone(worker_module.status_deadline(dict(status,formatVersion=version,deadline=999999)))

    def test_expired_handoff_verifies_without_new_signals(self):
        anchor={'pid':100,'seconds':1,'microseconds':0};command=dict(anchor,pid=101)
        with patch.object(process_module,'process_clock',return_value=0.):budget=worker_module.Termination().record()
        status=dict(worker_module.new_status(anchor,str(uuid.uuid4())),termination=budget,command=command,state='draining')
        worker_module.save_process_json(self.job/'supervision.json',status)
        worker_module.save_registry(self.job/'children.json',[{'leader':anchor,'members':[command]}])
        with patch.object(process_module,'process_clock',return_value=11.),patch.object(process_module,'process_identity',side_effect=lambda pid:command if pid==101 else None),patch.object(process_module,'group_members',return_value=[command]) as observe,patch.object(process_module.os,'kill') as kill:
            with self.assertRaises(worker_module.ProcessRecoveryError):worker_module.terminate_registered(self.job,budget=budget)
            kill.assert_not_called();self.assertGreaterEqual(observe.call_count,1)
        self.assertTrue((self.job/'supervision.json').exists())

    def test_supervisor_loop_error_preserves_control_ack_and_original_cause(self):
        script=self.supervisor_fixture("real=w.Settlement.step\nfailed=False\ndef step(self,*a,**kwargs):\n global failed\n if not failed:\n  failed=True\n  raise RuntimeError('original one-shot supervision error')\n return real(self,*a,**kwargs)\nw.Settlement.step=step")
        with self.assertRaisesRegex(worker_module.OperationalError,'original one-shot supervision error') as failure:
            with worker_module.ManagedChild([sys.executable,'-c','import time;time.sleep(.2)'],self.job,self.env,supervisor_script=script) as child:
                list(child.output_chunks(timeout=5))
        self.assertNotIsInstance(failure.exception,worker_module.ProcessRecoveryError)
        self.assertTrue(child.status['pipeDrainComplete']);self.assertFalse(child.status['recoveryRequired'])
        self.assertEqual(child.status['failureKind'],'supervision');self.assertFalse(child.registry.exists())

    def test_pipe_deadline_is_classified_between_process_sample_ticks(self):
        tree=ast.parse(PROCESS_SCRIPT.read_text())
        supervisor=next(n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='supervise')
        loop=next(n for n in ast.walk(supervisor) if isinstance(n,ast.While) and isinstance(n.test,ast.Constant) and n.test.value is True)
        arguments='control_open control pending engine status command stop work_settled drain_deadline wakeup'
        function=ast.parse('def probe('+','.join(arguments.split())+'):\n pass\n').body[0]
        function.body=[copy.deepcopy(loop)]
        reports=[];namespace=dict(process_module.__dict__)
        namespace.update(report=lambda state,**fields:reports.append(dict(state=state,**fields)),process_clock=lambda:100.)
        exec(compile(ast.fix_missing_locations(ast.Module(body=[function],type_ignores=[])),'<supervisor-loop>','exec'),namespace)
        class Control:
            def recv(self,*a):raise BlockingIOError()
        class Termination:
            started=90.;deadline=100.;expired=True
            def record(self):return {'deadline':100.}
        class Engine:
            termination=Termination();failure_kind=None;failure=None;next_sample=100.2
            def step(self):return False
            def fail(self,error,kind):self.failure=str(error);self.failure_kind=kind
        class Command:
            def poll(self):return 0
        status=dict(commandReturnCode=0,termination={'deadline':100.},processesSettled=True,pipeDrainComplete=False)
        rc=namespace['probe'](True,Control(),bytearray(),Engine(),status,Command(),[False],True,100.,None)
        self.assertEqual(rc,2);self.assertTrue(status['processesSettled'])
        self.assertEqual(reports[-1]['failureKind'],'pipeDrain');self.assertIn('output pipes',reports[-1]['failure'])

    def test_malformed_supervision_does_not_skip_known_command_cleanup(self):
        marker=self.job/'command-ready'
        code="import os,sys,time;from pathlib import Path;os.close(1);os.close(2);Path(sys.argv[1]).touch();time.sleep(60)"
        child=worker_module.ManagedChild([sys.executable,'-c',code,str(marker)],self.job,self.env);identity=None
        try:
            with self.assertRaises(worker_module.ProcessRecoveryError):
                with child:
                    identity=child.status['command'];deadline=time.monotonic()+5
                    while not marker.exists():
                        self.assertLess(time.monotonic(),deadline);time.sleep(.005)
                    os.kill(child.identity['pid'],signal.SIGKILL);child.process.wait(timeout=2)
                    (self.job/'supervision.json').write_text('{')
                    list(child.output_chunks(timeout=5))
            self.assertIsNone(worker_module.process_identity(identity['pid']))
            self.assertTrue(child.registry.exists());self.assertEqual((self.job/'supervision.json').read_text(),'{')
        finally:
            if identity and worker_module.process_identity(identity['pid'])==identity:os.kill(identity['pid'],signal.SIGKILL)

    def test_local_stop_budget_survives_missing_boot_identity(self):
        child=worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env)
        child.identity={'pid':100,'seconds':1,'microseconds':0}
        child.status=worker_module.new_status(child.identity,str(uuid.uuid4()))
        with patch.object(process_module,'boot_identity',return_value=None),patch.object(process_module,'process_clock',return_value=100.):child.stop()
        self.assertEqual(child.stop_termination.deadline,110.)
        with patch.object(process_module,'boot_identity',return_value=None),patch.object(process_module,'process_clock',return_value=111.),patch.object(process_module,'process_identity',return_value=None),patch.object(process_module,'group_members',return_value=[]):
            with self.assertRaises(worker_module.ProcessRecoveryError):child.fallback_step()
        self.assertIs(child.fallback.termination,child.stop_termination)
        self.assertEqual(child.fallback.termination.deadline,110.)

    def test_verified_context_exit_does_not_wait_for_an_empty_selector(self):
        selector_type=process_module.selectors.DefaultSelector
        class ReadySelector:
            def __init__(self):self.delegate=selector_type()
            def __enter__(self):return self
            def __exit__(self,*args):return self.delegate.__exit__(*args)
            def __getattr__(self,name):return getattr(self.delegate,name)
            def select(self,timeout=None):
                if not self.delegate.get_map() and timeout:
                    raise AssertionError('Verified command waited without any pending I/O')
                return self.delegate.select(timeout)
        patcher=None
        try:
            with worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env) as child:
                list(child.output_chunks(timeout=5))
                self.assertTrue(child.status['processesSettled']);self.assertTrue(child.pipes_drained)
                patcher=patch.object(process_module.selectors,'DefaultSelector',ReadySelector);patcher.start()
        finally:
            if patcher:patcher.stop()
        self.assertFalse(child.registry.exists())


    def test_interrupted_main_settles_registry_even_when_supervision_is_corrupt(self):
        config=self.job/'config.json';config.write_text('{}')
        process=subprocess.Popen([sys.executable,'-c','import time;time.sleep(60)'],start_new_session=True)
        self.addCleanup(lambda:process.poll() is None and process.kill())
        identity=worker_module.process_identity(process.pid)
        worker_module.save_registry(self.job/'children.json',[{'leader':identity,'members':[identity]}])
        (self.job/'supervision.json').write_text('{')
        class Worker:
            def __init__(self,*a):raise worker_module.WorkerInterrupted('stop')
        output=io.StringIO()
        with patch.object(worker_module,'Worker',Worker),patch.object(worker_module.os,'setsid'),patch.object(worker_module.signal,'signal'),patch.object(sys,'argv',[str(SCRIPT),'run',str(config),str(self.job)]),contextlib.redirect_stdout(output):
            with self.assertRaises(SystemExit):worker_module.main()
        process.wait(timeout=2)
        event=json.loads(output.getvalue());self.assertTrue(event['recoveryRequired'])
        self.assertIn('Invalid process evidence',event['message']);self.assertTrue((self.job/'supervision.json').exists())

    def test_internal_supervision_fault_preserves_work_through_worker_main(self):
        supervisor=self.supervisor_fixture("real=w.Settlement.step\nfailed=False\ndef step(self,*a,**kw):\n global failed\n if not failed:\n  failed=True\n  raise RuntimeError('internal supervision fault')\n return real(self,*a,**kw)\nw.Settlement.step=step")
        work=self.job/'unpublished';work.write_bytes(b'\x00\xffretained\r\n')
        patch_file=self.job/'changes.patch';patch_file.write_bytes(b'PATCH')
        config=self.job/'config.json';config.write_text('{}')
        code="""import importlib.util,os,sys
from pathlib import Path
spec=importlib.util.spec_from_file_location('w',sys.argv[1]);w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
class Worker:
 def __init__(self,*a):self.request={'id':'fixture'};self.checkpoint={};self.directory=Path(sys.argv[3])
 def perform(self):
  with w.ManagedChild([sys.executable,'-c','import time;time.sleep(.2)'],self.directory,dict(os.environ,HOLODECK_REQUEST_DIRECTORY=str(self.directory)),supervisor_script=SUPERVISOR) as child:list(child.output_chunks())
 def clean(self):self.directory.joinpath('unpublished').write_bytes(b'DISCARDED')
w.Worker=Worker
sys.argv=[sys.argv[1],'run',sys.argv[2],sys.argv[3]]
w.main()
""".replace('SUPERVISOR',repr(str(supervisor)))
        result=subprocess.run([sys.executable,'-B','-I','-c',code,str(SCRIPT),str(config),str(self.job)],capture_output=True,text=True,timeout=10)
        self.assertEqual(result.returncode,1,result.stderr)
        event=json.loads(result.stdout);self.assertEqual(event['failureKind'],'supervision');self.assertFalse(event['recoveryRequired'])
        self.assertEqual(work.read_bytes(),b'\x00\xffretained\r\n');self.assertEqual(patch_file.read_bytes(),b'PATCH')

    def test_all_base_exception_cancellations_keep_recovery_metadata_and_work(self):
        config=self.job/'config.json';config.write_text('{}')
        for kind in (worker_module.WorkerInterrupted,KeyboardInterrupt,SystemExit):
            work=self.job/'changes.patch';work.write_bytes(b'RETAIN')
            class Worker:
                request={'id':'fixture'};checkpoint={};directory=self.job
                def __init__(self,*a):pass
                def perform(self):
                    error=kind('cancelled')
                    process_module.interruption_cleanup(error,worker_module.ProcessRecoveryError('unresolved ownership'),True)
                    raise error
                def clean(self):work.unlink()
            output=io.StringIO()
            with patch.object(worker_module,'Worker',Worker),patch.object(worker_module.os,'setsid'),patch.object(worker_module.signal,'signal'),patch.object(worker_module,'terminate_registered'),patch.object(sys,'argv',[str(SCRIPT),'run',str(config),str(self.job)]),contextlib.redirect_stdout(output):
                with self.assertRaises(SystemExit):worker_module.main()
            event=json.loads(output.getvalue());self.assertTrue(event['recoveryRequired']);self.assertEqual(event['failureKind'],'interrupted')
            self.assertIn('unresolved ownership',event['message']);self.assertEqual(work.read_bytes(),b'RETAIN')

    def test_oversized_control_frames_close_channel_without_starving_settlement(self):
        tree=ast.parse(PROCESS_SCRIPT.read_text())
        supervisor=next(n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='supervise')
        loop=next(n for n in ast.walk(supervisor) if isinstance(n,ast.While) and isinstance(n.test,ast.Constant) and n.test.value is True)
        function=ast.parse('def probe(control_open,control,pending,engine,status,command,stop,work_settled,drain_deadline,wakeup):\n pass\n').body[0]
        function.body=[copy.deepcopy(loop)]
        for complete in (False,True):
            with self.subTest(complete=complete):
                reports=[];namespace=dict(process_module.__dict__)
                namespace.update(report=lambda state,**fields:reports.append(dict(state=state,**fields)),process_clock=lambda:100.)
                exec(compile(ast.fix_missing_locations(ast.Module(body=[function],type_ignores=[])),'<supervisor-loop>','exec'),namespace)
                class Control:
                    closed=False
                    def recv(self,*a):raise BlockingIOError()
                    def close(self):self.closed=True
                class Termination:
                    started=100.;deadline=110.;expired=False
                    def record(self):return {'deadline':110.}
                    def begin(self):pass
                class Engine:
                    termination=Termination();failure_kind=None;failure=None;next_sample=100.;calls=0
                    def step(self):self.calls+=1;return True
                    def fail(self,error,kind):self.failure=str(error);self.failure_kind=kind
                class Command:
                    def poll(self):return 0
                class Wakeup:
                    calls=0
                    def wait(self,*a):
                        self.calls+=1
                        if self.calls>3:raise AssertionError('Control rejection starved settlement')
                    def forget(self,*a):pass
                control=Control();engine=Engine();wakeup=Wakeup()
                payload=bytearray(b'{"action":"'+b'x'*(worker_module.REGISTRY_LIMIT+1)+(b'"}\n' if complete else b''))
                status=dict(commandReturnCode=0,termination={'deadline':110.},processesSettled=False,pipeDrainComplete=True)
                rc=namespace['probe'](True,control,payload,engine,status,Command(),[False],False,None,wakeup)
                self.assertEqual(rc,2);self.assertTrue(control.closed);self.assertGreater(engine.calls,0)
                self.assertLessEqual(wakeup.calls,2);self.assertEqual(reports[-1]['failureKind'],'control')
                self.assertFalse(reports[-1]['recoveryRequired']);self.assertIn('64 KiB',reports[-1]['failure'])

    def test_supervisor_internal_fault_preserves_partial_control_frame(self):
        tree=ast.parse(PROCESS_SCRIPT.read_text())
        supervisor=next(n for n in tree.body if isinstance(n,ast.FunctionDef) and n.name=='supervise')
        loop=next(n for n in ast.walk(supervisor) if isinstance(n,ast.While) and isinstance(n.test,ast.Constant) and n.test.value is True)
        function=ast.parse('def probe(control_open,control,pending,engine,status,command,stop,work_settled,drain_deadline,wakeup):\n pass\n').body[0]
        function.body=[copy.deepcopy(loop)];reports=[];namespace=dict(process_module.__dict__)
        namespace.update(report=lambda state,**fields:reports.append(dict(state=state,**fields)),process_clock=lambda:100.)
        exec(compile(ast.fix_missing_locations(ast.Module(body=[function],type_ignores=[])),'<supervisor-loop>','exec'),namespace)
        class Control:
            calls=0;closed=False
            def recv(self,*a):
                self.calls+=1
                if self.calls==1:raise BlockingIOError()
                return b'ined","sessionID":"s"}\n'
            def close(self):self.closed=True
        class Termination:
            started=100.;deadline=110.;expired=False
            def record(self):return {'deadline':110.}
            def begin(self):pass
        class Engine:
            termination=Termination();failure_kind=None;failure=None;next_sample=100.;calls=0
            def step(self):
                self.calls+=1
                if self.calls==1:raise RuntimeError('one-shot fault')
                return True
            def fail(self,error,kind):self.failure=str(error);self.failure_kind=self.failure_kind or kind
        class Command:
            def poll(self):return 0
        class Wakeup:
            def wait(self,*a):pass
            def forget(self,*a):pass
        control=Control();status=dict(sessionID='s',commandReturnCode=0,termination={'deadline':110.},processesSettled=False,pipeDrainComplete=False)
        namespace['probe'](True,control,bytearray(b'{"action":"dra'),Engine(),status,Command(),[False],False,None,Wakeup())
        self.assertTrue(status['pipeDrainComplete']);self.assertFalse(control.closed)
        self.assertFalse(reports[-1]['recoveryRequired']);self.assertEqual(reports[-1]['failureKind'],'supervision')

    def test_boot_identity_caches_success_but_retries_failures(self):
        boot=str(uuid.uuid4())
        with patch.object(process_module,'_boot_identity',None),patch.object(process_module,'read_boot_identity',side_effect=[None,boot]) as read:
            self.assertIsNone(worker_module.boot_identity())
            self.assertEqual(worker_module.boot_identity(),boot)
            self.assertEqual(worker_module.boot_identity(),boot)
            self.assertEqual(read.call_count,2)

    def test_failed_evidence_reads_follow_observation_interval(self):
        child=worker_module.ManagedChild(['/usr/bin/true'],self.job,self.env)
        child.identity={'pid':100,'seconds':1,'microseconds':0};child.status=worker_module.new_status(child.identity,str(uuid.uuid4()))
        class Fallback:
            identities=[];entries=[]
            class termination:expired=False
            def step(self):return False
        child.fallback=Fallback();child.fallback_evidence_error='bad evidence';now=[100.]
        with patch.object(process_module,'process_clock',side_effect=lambda:now[0]),patch.object(process_module,'read_supervision',side_effect=worker_module.ProcessRecoveryError('bad evidence')) as status,patch.object(process_module,'read_registry',return_value=[]) as registry:
            for _ in range(40):self.assertFalse(child.fallback_step())
            self.assertEqual(status.call_count,1);self.assertEqual(registry.call_count,1)
            now[0]+=.25;self.assertFalse(child.fallback_step())
            self.assertEqual(status.call_count,2);self.assertEqual(registry.call_count,2)


if __name__=='__main__': unittest.main()
