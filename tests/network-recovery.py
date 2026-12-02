#!/usr/bin/env python3
"""Run: python3 tests/network-recovery.py (host bash; no Kindle or network needed)."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]

# Only device commands are faked; the production loop and readiness helper run.
STUB = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
p = pathlib.Path(os.environ['CASE_DIR'])
name, args = pathlib.Path(sys.argv[0]).name, sys.argv[1:]
state = json.loads((p/'state').read_text())
plans = json.loads(os.environ['PLANS'])
interface = p/'sys/class/net/wlan0'
def save():
    (p/'state').write_text(json.dumps(state))
def event(*value):
    with (p/'events').open('a') as f:
        f.write(json.dumps([state['cycle'], *value])+'\n')
def mode():
    return plans[state['cycle']][state['retry']]
def update_interface():
    if state['wifi'] == 1 and mode() != 'bad':
        interface.mkdir(parents=True, exist_ok=True)
    elif interface.exists():
        interface.rmdir()
if name == 'ping':
    sys.exit(0 if interface.exists() and mode() != 'icmp' else 1)
elif name == 'lipc-get-prop':
    if args[-1] == 'wirelessEnable':
        if state.pop('empty_read', False): save()
        else: print(state['wifi'])
    elif args[-1] == 'status': print('Battery Level: 50%')
elif name == 'lipc-set-prop' and args[-2] == 'wirelessEnable':
    state['wifi'] = int(args[-1]); save()
    if not (state['wifi'] == 0 and state.get('linger')): update_interface()
    event('wifi', state['wifi'])
elif name == 'eips':
    if args == ['-i']: print('xres: 600 yres: 800')
    elif not args: print('usage -y')
    # Native eips on the tested Kindle rejects !: character not available.
    elif args == ['0', '0', '!']: sys.exit(1)
    else:
        if '-g' in args:
            assert pathlib.Path(args[args.index('-g')+1]).is_file(), 'display image missing'
        if '-f' in args and state.get('draw_fails'):
            state['draw_fails'] -= 1; save(); event('screen-failed', *args); sys.exit(1)
        event('screen', *args)
elif name == 'curl':
    assert state['wifi'] == 1 and interface.exists(), 'fetch without network'
    event('image' if '-o' in args else 'metadata')
    if '-o' in args:
        pathlib.Path(args[args.index('-o')+1]).write_text('image')
    else:
        # A new filename every refresh, as the TRMNL server sends.
        print(json.dumps(dict(image_url='https://example.invalid/image', filename=f"display-{state['cycle']}.png",
                              refresh_rate=900), separators=(",", ":")))
elif name == 'sleep':
    event('sleep', int(args[0]))
    if args == ['1'] and state.get('linger'):
        state['linger'] -= 1; save()
        if not state['linger']: update_interface()
    if args == ['20']:
        state['retry'] += 1; save()
        assert state['retry'] == 1, 'more than one activation retry'
elif name == 'test-suspend':
    alarm = next(p.glob('sys/class/rtc/rtc*/wakealarm'))
    event('suspend', alarm.read_text().strip(), state['wifi'])
    event('wlan0-at-suspend', interface.exists())
    state['cycle'] += 1; state['retry'] = 0; save()
    if state['cycle'] == len(plans): sys.exit(99)
    update_interface()
'''


def run_case(name, plans, delays, policy=2, initial=1, debug=False, empty_read=False, closed_stdout=False, rtc='rtc1',
             linger=0, draw_fails=0):
    with tempfile.TemporaryDirectory() as directory:
        p = Path(directory)
        (p/'bin').mkdir()
        for command in ['ping', 'lipc-get-prop', 'lipc-set-prop', 'eips', 'curl', 'sleep', 'test-suspend', 'initctl']:
            path = p/'bin'/command
            path.write_text(STUB)
            path.chmod(0o755)
        (p/'state').write_text(json.dumps(dict(cycle=0, retry=0, wifi=initial, empty_read=empty_read, linger=linger, draw_fails=draw_fails)))
        if initial == 1 and plans[0][0] != 'bad':
            (p/'sys/class/net/wlan0').mkdir(parents=True)
        (p/'events').touch()
        (p/'wifi-error.png').write_bytes((ROOT/'zip_example/wifi-error.png').read_bytes())
        for filename in [f'sys/class/rtc/{rtc}/wakealarm', 'sys/devices/system/cpu/cpu0/cpufreq/scaling_governor']:
            (p/filename).parent.mkdir(parents=True, exist_ok=True)
        # Copy only known source files, never credentials or a user's config.
        for filename in ['TRMNL.sh', 'utils.sh', 'wait-for-wifi.sh']:
            script = (ROOT/'zip_example'/filename).read_text()
            if filename == 'TRMNL.sh':
                replacements = {
                    '/etc/init.d/framework stop': ':',
                    'MAC_ADDRESS=$(get_mac_address)': 'MAC_ADDRESS=TEST_MAC',
                    'echo "mem" > /sys/power/state': 'test-suspend || exit $?',
                    '/sys/': str(p/'sys')+'/',
                    '/tmp/trmnl-kindle': str(p/'cache'),
                }
                for old, new in replacements.items():
                    assert old in script, f'hardware substitution missing: {old}'
                    script = script.replace(old, new)
            else:
                script = script.replace('/sys/', str(p/'sys')+'/')
            # Any remaining hardware paths must be inside the disposable directory.
            assert '/etc/init.d/' not in script
            assert '/sys/' not in script.replace(str(p/'sys')+'/', ''), filename
            (p/filename).write_text(script)
        (p/'wait-for-wifi.sh').chmod(0o755)
        (p/'TRMNL_config.sh').write_text(
            f'API_KEY=TEST_ONLY\nMIN_REFRESH_RATE=420\nWIFI_MANAGEMENT={policy}\nDEBUG_MODE={str(debug).lower()}\n')
        env = dict(os.environ, PATH=str(p/'bin')+':'+os.environ['PATH'], CASE_DIR=str(p), PLANS=json.dumps(plans))
        # KUAL leaves the script with a dead stdout; a closed descriptor fails the same way.
        # TRMNL.sh must redirect it first: the empty-stderr check below catches any write error.
        command = ['bash', '-c', 'exec >&-; exec bash ./TRMNL.sh'] if closed_stdout else ['bash', './TRMNL.sh']
        result = subprocess.run(command, cwd=p, env=env, capture_output=True, text=True, timeout=30)
        assert result.returncode == 99 and not result.stderr, (name, result.returncode, result.stderr)
        # /tmp on a Kindle is a small RAM disk: earlier images must not pile up there.
        cached = sorted(f.name for f in (p/'cache').glob('*.png'))
        assert len(cached) <= 1, (name, cached)
        events = [json.loads(line) for line in (p/'events').read_text().splitlines()]
        for cycle, (plan, delay) in enumerate(zip(plans, delays)):
            actual = [e[1:] for e in events if e[0] == cycle]
            failed = plan[-1] == 'bad'
            assert [e[1] for e in actual if e[0] == 'suspend'] == [f'+{delay}'], (name, actual)
            # With the radio turned off for sleep, suspend waits (up to 20 s) for wlan0 to go.
            if actual[-2][-1] == 0 and linger <= 20:
                assert actual[-1] == ['wlan0-at-suspend', False], (name, actual)
            assert actual.count(['sleep', 20]) == (1 if plan[0] == 'bad' else 0), (name, actual)
            if plan[0] == 'bad':
                retry = actual.index(['sleep', 20])
                assert actual[retry-1:retry+2] == [['wifi', 0], ['sleep', 20], ['wifi', 1]], (name, actual)
            assert actual.count(['metadata']) == (0 if failed else 1), (name, actual)
            screens = [e for e in actual if e[0] == 'screen']
            if failed:
                if debug:
                    assert screens[0] == ['screen', '-c'], (name, screens)
                    assert ['screen', '0', '0', 'TRMNL Kindle Debug Script'] in screens, (name, screens)
                    assert ['screen', '-g', './wifi-error.png'] in screens, (name, screens)
                else:
                    assert screens == [['screen', '-g', './wifi-error.png']], (name, screens)
                assert actual[-1][-1] == 0, (name, actual)  # failed attempts sleep with radio off
            else:
                assert ['screen', '-g', './wifi-error.png'] not in screens, (name, screens)
                # Drawn over the old image with a full refresh; never cleared to blank first.
                # (Debug mode still clears once at the start of each cycle, before its text.)
                assert screens.count(['screen', '-c']) == (1 if debug else 0), (name, screens)
                assert sum(1 for e in screens if e[1:3] == ['-f', '-g']) == 1, (name, screens)
                fails = [e for e in actual if e[0] == 'screen-failed']
                assert len(fails) == (draw_fails if cycle == 0 else 0), (name, actual)
                policy_state = (0 if empty_read else initial) if policy == 0 else int(policy == 1)
                assert actual[-1][-1] == policy_state, (name, actual)
        print('PASS', name)


def run_wait_loop_case(name):
    """The readiness helper must give up even when every stdout write fails."""
    with tempfile.TemporaryDirectory() as directory:
        p = Path(directory)
        (p/'bin').mkdir()
        for command, body in [('ping', 'echo ping >>attempts; exit 1'), ('sleep', 'exit 0')]:
            (p/'bin'/command).write_text(f'#!/bin/sh\n{body}\n')
            (p/'bin'/command).chmod(0o755)
        (p/'wait-for-wifi.sh').write_text((ROOT/'zip_example/wait-for-wifi.sh').read_text())
        env = dict(os.environ, PATH=str(p/'bin')+':'+os.environ['PATH'])
        result = subprocess.run(['bash', '-c', 'exec >&-; exec bash ./wait-for-wifi.sh 10.255.255.1'],
                                cwd=p, env=env, capture_output=True, text=True, timeout=20)
        assert result.returncode == 1, (name, result.returncode, result.stderr)
        assert (p/'attempts').read_text().count('ping') == 31, name  # max_retry + 1, then give up
        print('PASS', name)


if __name__ == '__main__':
    run_wait_loop_case('readiness helper gives up with dead stdout')
    run_case('failure then next-wake recovery with dead stdout', [['bad', 'bad'], ['up']], [420, 900], closed_stdout=True)
    run_case('failure then next-wake recovery', [['bad', 'bad'], ['up']], [420, 900])
    run_case('one retry recovers', [['bad', 'up']], [900])
    run_case('filtered ICMP', [['icmp', 'icmp']], [900])
    run_case('last refresh interval reused', [['up'], ['bad', 'bad'], ['up']], [900, 900, 900])
    for policy, initial in [(1, 1), (0, 1), (0, 0)]:
        run_case(f'policy {policy}, initial {initial}', [['bad', 'bad'], ['up']], [420, 900], policy, initial)
    run_case('debug failure retains upstream diagnostics', [['up'], ['bad', 'bad']], [900, 900], debug=True)
    run_case('unknown initial auto state sleeps with Wi-Fi off', [['up']], [900], policy=0, empty_read=True)
    run_case('wake alarm on rtc0 (11th gen Kindle)', [['up'], ['up']], [900, 900], rtc='rtc0')
    run_case('suspend waits for wlan0 to go (Voyage Wi-Fi chip)', [['up'], ['up']], [900, 900], policy=1, initial=0, linger=6)
    run_case('failed draw is retried once', [['up'], ['up']], [900, 900], draw_fails=1)
