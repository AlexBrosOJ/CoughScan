"""Generate fixed 16 kHz frontend tables used by LocalFeatures.swift."""
import numpy as np
import librosa
from scipy.fft import dct
mel = lambda hz: 1127*np.log1p(hz/700)
edges = np.linspace(mel(125),mel(7500),66)
bins = mel(np.linspace(0,8000,257))[:,None]
slopes = (bins-edges)/np.diff(edges)[0]
yam = np.maximum(0,np.minimum(slopes[:,:-2],-slopes[:,2:])).T
with open("CoughScan/Filters.bin","wb") as file:
    for matrix in [yam,librosa.filters.mel(sr=16000,n_fft=2048),
                   dct(np.eye(128),axis=0,norm="ortho")[:13]]:
        matrix.astype("<f4").tofile(file)

# Tabulate the reference resampler's impulse response for every fractional
# output phase. Keep 512 input samples on either side of the sample center.
import math
import soxr
with open("CoughScan/Resampling.bin","wb") as file:
    for rate in (48000,44100):
        gcd = math.gcd(rate,16000)
        up, down = 16000//gcd, rate//gcd
        center = 2048//down*down
        phases = np.arange(up)[:,None]
        indices = phases*down//up + np.arange(-512,513)
        impulses = np.zeros((8192,down),dtype=np.float32)
        impulses[center+np.arange(down),np.arange(down)] = 1
        response = np.concatenate([soxr.resample(block, rate,16000,quality="HQ")
                                   for block in np.array_split(impulses, (down+15)//16, axis=1)],axis=1)
        table = response[center*up//down+phases-(indices//down)*up,indices%down]
        table.astype("<f4").tofile(file)
