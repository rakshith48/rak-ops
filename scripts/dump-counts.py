import sys,re,collections
counts=collections.OrderedDict(); cur=None; tables=[]; policies=0; lines=0
for raw in sys.stdin.buffer:
    lines+=1
    if cur is not None:
        if raw==b'\\.\n': cur=None
        else: counts[cur]+=1
        continue
    l=raw.decode('utf-8','replace')
    m=re.match(r'COPY (\S+) ',l)
    if m: cur=m.group(1); counts[cur]=0; continue
    m=re.match(r'CREATE TABLE (\S+)',l)
    if m: tables.append(m.group(1))
    if l.startswith('CREATE POLICY'): policies+=1
print(f"sql_lines={lines} create_table={len(tables)} policies={policies} copy_blocks={len(counts)}")
for t,c in counts.items(): print(f"{t}\t{c}")
