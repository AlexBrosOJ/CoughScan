"""Run from iOS repo with ../Yam checked out and official AudioSet yamnet.h5."""
import hashlib, io, sys, zipfile
from pathlib import Path
import h5py, joblib, numpy as np
from coremltools.models import datatypes, utils
from coremltools.models.neural_network import NeuralNetworkBuilder

out = Path("CoughScan")
yam = Path(sys.argv[1])
assert hashlib.sha256(yam.read_bytes()).hexdigest() == "13c3308955bbfaef262f175ac9c40e47b134573a93984f009220dd7cc12a1744"

def network(shape, output, size):
    return NeuralNetworkBuilder([("data", datatypes.Array(*shape))], [(output, datatypes.Array(size))])

def save(name):
    for features in (net.spec.description.input, net.spec.description.output):
        for feature in features:
            feature.type.multiArrayType.dataType = 65568  # FLOAT32
    utils.save_spec(net.spec, str(out / (name + ".mlmodel")))

net = network((1,96,64), "embedding", 1024)
x = "data"
with h5py.File(yam) as weights:
    for layer in range(1,15):
        for kind in (["conv"] if layer == 1 else ["depthwise_conv","pointwise_conv"]):
            key = f"layer{layer}/{kind}"
            name = key.replace("/", "_")
            depth = kind == "depthwise_conv"
            w = weights[f"{key}/{key}/{'depthwise_' if depth else ''}kernel:0"][:]
            if depth:
                w = w.transpose(0,1,3,2)
            side, _, channels, count = w.shape
            stride = 2 if layer in (1,3,5,7,13) and kind != "pointwise_conv" else 1
            bn = weights[f"{key}/bn/{key}/bn"]
            scale = 1 / np.sqrt(bn["moving_variance:0"][:] + 1e-4)
            bias = bn["beta:0"][:] - bn["moving_mean:0"][:] * scale
            net.add_convolution(name, channels, count, side, side, stride, stride,
                                "same", count if depth else 1, w*scale, bias, True,
                                input_name=x, output_name=name)
            x = name+"_relu"
            net.add_activation(x,"RELU",name,x)
net.add_pooling("avg",3,2,1,1,"AVERAGE","VALID",x,"embedding",is_global=True)
save("AudioEmbedding")

net = network((2079,), "score", 1)
scaler = joblib.load("../Yam/cough_scaler_final_optimized.pkl")
assert not scaler.clip
net.add_scale("scale", scaler.scale_, scaler.min_, True, "data","scaled",
              shape_scale=[2079],shape_bias=[2079])
archive = zipfile.ZipFile("../Yam/cough_detection_final_optimized.keras")
weights = h5py.File(io.BytesIO(archive.read("model.weights.h5")))
def params(kind, i):
    group = weights["layers/"+kind+(f"_{i}" if i else "")+"/vars"]
    return [group[str(j)][:] for j in range(len(group))]

def norm(i,x):
    gamma, beta, mean, var = params("batch_normalization",i)
    y = f"bn{i}"
    net.add_batchnorm(y,len(gamma),gamma,beta,mean,var,x,y,epsilon=.001)
    return y

def dense(i,x,activation="RELU"):
    w,b = params("dense",i)
    y = f"dense{i}"
    net.add_inner_product(y,w.T,b,*w.shape,True,x,y)
    if not activation:
        return y
    z = "score" if i == 8 else y+"_act"
    net.add_activation(z,activation,y,z)
    return z

x = norm(0,"scaled")
net.add_elementwise("gate",[x,dense(0,x,"SIGMOID")],"gated","MULTIPLY")
net.add_elementwise("residual",[norm(1,dense(1,"gated")),dense(2,"gated",None)],"sum","ADD")
net.add_activation("relu","RELU","sum","hidden")
a = norm(2,dense(3,"hidden"))
b = norm(3,dense(4,a))
c = dense(5,b)
net.add_elementwise("merge",[a,b,c,dense(6,c)],"merged","CONCAT")
dense(8,dense(7,"merged"),"SIGMOID")
save("CoughHead")
