import sys,struct,pathlib,shutil
root=pathlib.Path(sys.argv[1]); here=pathlib.Path(__file__).parent
base=(here/'base.flac').read_bytes(); pos=4; info=None
while True:
    head=base[pos]; size=int.from_bytes(base[pos+1:pos+4],'big')
    if head&127==0: info=base[pos+4:pos+4+size]
    pos+=4+size
    if head&128: break
audio=base[pos:]
def flac(tags,audio=audio):
    c=struct.pack('<I',3)+b'lab'+struct.pack('<I',len(tags))
    for k,v in tags.items():
        e=f'{k}={v}'.encode(); c+=struct.pack('<I',len(e))+e
    return b'fLaC'+b'\0'+len(info).to_bytes(3,'big')+info+b'\x84'+len(c).to_bytes(3,'big')+c+audio
def song(path,**tags):
    p=root/path; p.parent.mkdir(parents=True,exist_ok=True); p.write_bytes(flac({k.upper():v for k,v in tags.items()}))
for a in range(14):
    title=f'{chr(65+a)} Album {a:03}'; artist=f'{chr(90-a//2)} Artist {a//2:02}'
    for t in range(1,6):
        song(f'{title}/{t:02}.flac',title=f'{chr(65+(a*7+t)%26)} Song {a:03}-{t}',artist=artist,albumartist=artist,album=title,tracknumber=t,date=2000+a)
    shutil.copy(here/f'covers/{a}.jpg',root/title/'cover.jpg')
# A song file that can't be played between two good ones.
song('Broken/01.flac',title='Good One',artist='Broken',albumartist='Broken',album='Aa Broken',tracknumber=1)
song('Broken/03.flac',title='Good Three',artist='Broken',albumartist='Broken',album='Aa Broken',tracknumber=3)
junk=b'not audio '*4000
(root/'Broken/02.flac').write_bytes(flac(dict(TITLE='Bad Two',ARTIST='Broken',ALBUMARTIST='Broken',ALBUM='Aa Broken',TRACKNUMBER=2),junk))
(root/'Dead').mkdir()
(root/'Dead/01.flac').write_bytes(flac(dict(TITLE='Dead Song',ARTIST='Broken',ALBUMARTIST='Broken',ALBUM='Ab Dead',TRACKNUMBER=1),junk))
# Japanese, with .lrc files in UTF-8 and Shift JIS.
lrc='[00:01.00]心に穴が空いた\n[00:04.00]君の声が聞こえる\n[00:08.00]夜の向こうに消えていく\n[00:30.00]さよならだけが人生だ\n'
for n,enc in ((1,'utf-8'),(2,'shift_jis')):
    song(f'Aa Lyrics/0{n}.flac',title=f'歌 {enc}',artist='Lyrics',albumartist='Lyrics',album='Aa Lyrics',tracknumber=n)
    (root/f'Aa Lyrics/0{n}.lrc').write_bytes(lrc.encode(enc))
# A chosen cover (Change Artwork) for E Album 004, to see that it survives a rename.
import hashlib
md5=lambda t:hashlib.md5(t.encode()).hexdigest()
over=root.parent.parent/'Library/Application Support/ArtworkOverrides'; over.mkdir(parents=True,exist_ok=True)
shutil.copy(here/'covers/13.jpg',over/(md5('album:'+md5('artist:x artist 02|e album 004'))+'.img'))
