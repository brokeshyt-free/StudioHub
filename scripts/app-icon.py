"""Pack the supplied PNG sizes into a macOS icon without resampling."""
from pathlib import Path
from struct import pack
import sys
def entry(key, data):
    return pack('>4sI',key.encode(),8+len(data))+data
sizes = {'icp4':'16x16','icp5':'32x32','ic11':'16x16@2x','ic12':'32x32@2x','ic07':'128x128','ic13':'128x128@2x','ic08':'256x256','ic14':'256x256@2x','ic09':'512x512','ic10':'512x512@2x'}
parts = [entry(key,(Path(sys.argv[1])/f'icon_{size}.png').read_bytes()) for key,size in sizes.items()]
Path(sys.argv[2]).write_bytes(entry('icns',b''.join(parts)))
