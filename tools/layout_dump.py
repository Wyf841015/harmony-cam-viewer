import json
import sys

path = sys.argv[1] if len(sys.argv) > 1 else 'cur.xml'
data = json.load(open(path, encoding='utf-8'))


def walk(n):
    a = n.get('attributes', {})
    t = a.get('text') or a.get('originalText') or ''
    if t:
        print(a.get('bounds', ''), repr(t))
    for c in n.get('children', []):
        walk(c)


walk(data)
