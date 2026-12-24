import sys,struct,pathlib,shutil
root=pathlib.Path(sys.argv[1]); here=pathlib.Path(__file__).parent
base=(here/'base.flac').read_bytes(); pos=4; info=None
while True:
    head=base[pos]; size=int.from_bytes(base[pos+1:pos+4],'big')
    if head&127==0: info=base[pos+4:pos+4+size]
    pos+=4+size
    if head&128: break
audio=base[pos:]
def flac(tags):
    c=struct.pack('<I',3)+b'lab'+struct.pack('<I',len(tags))
    for k,v in tags.items():
        e=f'{k}={v}'.encode(); c+=struct.pack('<I',len(e))+e
    return b'fLaC'+b'\0'+len(info).to_bytes(3,'big')+info+b'\x84'+len(c).to_bytes(3,'big')+c+audio
for a in range(300):
    title=f'{chr(65+a%26)} Album {a:03}'; artist=f'{chr(90-a//4%26)} Artist {a//4:02}'
    d=root/title; d.mkdir(parents=True,exist_ok=True)
    shutil.copy(here/f'covers/{a%24}.jpg',d/'cover.jpg')
    for t in range(1,9):
        (d/f'{t:02}.flac').write_bytes(flac({'TITLE':f'{chr(65+(a*7+t)%26)} Song {a:03}-{t}','ARTIST':artist,'ALBUMARTIST':artist,'ALBUM':title,'TRACKNUMBER':t,'DATE':2000+a%25}))
