"""Un exit zero di psql da solo non attesta le asserzioni di pgTAP."""
import re
import sys


def cases(output):
    numbers = []
    plan = None
    for line in output.splitlines():
        line = line.strip()
        if re.match(r'^(not ok\b|Bail out!|# (?:Looks like|Failed test))', line, re.I):
            return 0
        if re.match(r'^(?:ok\b|1\.\.)', line):
            if plan is not None or re.search(r'#\s*(?:skip|todo)\b', line, re.I):
                return 0
            if re.fullmatch(r'1\.\.[1-9][0-9]*', line):
                plan = int(line[3:])
            else:
                test = re.fullmatch(r'ok ([1-9][0-9]*)(?: - .+)?', line)
                if not test or int(test[1]) != len(numbers) + 1:
                    return 0
                numbers.append(test[1])
    return plan if numbers and len(numbers) == plan else 0


if __name__ == '__main__':
    count = cases(sys.stdin.read())
    if count < 37:
        sys.exit('FAIL piano o asserzioni pgTAP')
    print(f'PASS pgTAP {count}')
