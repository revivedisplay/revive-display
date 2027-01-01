import re,sys
L=open(sys.argv[1]).read().splitlines(); cur=None; B=[]
for l in L:
    m=re.search(r'\+-o (\S+)\s+<class (\w+)',l)
    if m: cur=[m[1],m[2],l.index('+-o'),[]]; B.append(cur)
    elif cur and '=' in l: cur[3].append(l.strip(' |'))
for n,c,d,b in B:
    if 'AppleThunderboltDP' in c or ('IOThunderboltPort'==c and any('"DP or HDMI' in x for x in b)):
        print(' '*(d//2)+n,c.replace('AppleThunderbolt',''),'; '.join(x for x in b if re.search(r'"(Max Credits|Device ID|DP State|Desired DP State|HPD State|Failed.*|Required Band.*)" =',x))[:230])
