"""Linux CLI probe: report the child process peak RSS, not a Python allocation estimate."""
import argparse
import os
import tempfile
import time


def measure(path, size, tool, action):
    started = time.monotonic()
    pid = os.fork()
    if not pid:
        try:
            with open(os.devnull, 'wb') as sink:
                os.dup2(sink.fileno(), 1)
            os.execv(tool, [tool, action, path])
        finally:
            os._exit(127)
    _, status, usage = os.wait4(pid, 0)
    if status:
        raise SystemExit(f'{tool} {action} failed: {status}')
    elapsed = time.monotonic() - started
    print(f'{tool} {action}: {size} bytes, peak {usage.ru_maxrss} KiB, {elapsed:.3f} s')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('tools', nargs='*', default=['build/air4'])
    parser.add_argument('--bindings', type=int, default=150000)
    args = parser.parse_args()
    with tempfile.NamedTemporaryFile(mode='w', encoding='ascii') as f:
        print('air 4.0; module @m {def @f(%x:i8)->i8 as ^k {', file=f)
        for i in range(args.bindings):
            print(f'let %x{i} = add(%x,1:i8);', file=f)
        print('<%x|^k>}}', file=f)
        f.flush()
        for tool in args.tools:
            for action in ('diagnostics', 'check'):
                measure(f.name, f.tell(), tool, action)
