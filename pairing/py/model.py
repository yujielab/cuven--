"""解码网络：极坐标图（24 × 192，角向首尾相接）→ 每个点的 D 软正负。
只有 3×3 空洞卷积 + ReLU，没有 BN —— iOS 上用 Metal 手写的计算着色器逐层跑，网页（以后要扫描时）用 WebGL 同一套。"""
import torch, torch.nn as nn, torch.nn.functional as F
import json, struct

LAYERS = [  # (输入通道, 输出通道, 径向空洞, 角向空洞)
    (2, 24, 1, 1),
    (24, 24, 1, 2),
    (24, 24, 2, 4),
    (24, 24, 2, 8),
    (24, 24, 4, 16),
    (24, 24, 1, 2),
    (24, 24, 1, 1),
]

class CircConv(nn.Module):
    def __init__(self, cin, cout, dr, da):
        super().__init__()
        self.dr, self.da = dr, da
        self.conv = nn.Conv2d(cin, cout, 3, dilation=(dr, da))
    def forward(self, x):
        x = F.pad(x, (self.da, self.da, 0, 0), mode='circular')       # 角向首尾相接
        x = F.pad(x, (0, 0, self.dr, self.dr))                          # 径向补 0
        return self.conv(x)

class Net(nn.Module):
    def __init__(self):
        super().__init__()
        self.body = nn.ModuleList([CircConv(*l) for l in LAYERS])
        self.head = nn.Conv2d(LAYERS[-1][1], 1, 1)
    def forward(self, x):
        for m in self.body: x = F.relu(m(x))
        return torch.tanh(self.head(x))

# ── 深的残差网络：stem → N 个残差块（两层 3×3 空洞卷积 + BN，空洞按块轮换）→ 1×1 + tanh ──
# BN 只在训练时用，导出时折进卷积的权重和偏置：手机上仍然只有卷积、ReLU、加法
DIL = [(1, 1), (1, 2), (2, 4), (2, 8), (4, 16), (1, 1)]           # (径向, 角向) 按块轮换
ARCHS = {  # 名字: (宽度, 残差块数)；每块两层卷积
    'tiny': None,                  # 原来的 7 层（Net）
    'res8x48': (48, 8),            # 16 层卷积 + stem，约 33 万参数
    'res16x64': (64, 16),          # 32 层，约 120 万
    'res24x96': (96, 24),          # 48 层，约 400 万
    'res32x128': (128, 32),        # 64 层，约 950 万
}

class Block(nn.Module):
    def __init__(self, w, dr, da):
        super().__init__()
        self.c1, self.b1 = CircConv(w, w, dr, da), nn.BatchNorm2d(w)
        self.c2, self.b2 = CircConv(w, w, dr, da), nn.BatchNorm2d(w)
        nn.init.zeros_(self.b2.weight)                                   # 刚开始每块都是恒等：很深也练得动
    def forward(self, x):
        return F.relu(x + self.b2(self.c2(F.relu(self.b1(self.c1(x))))))

class ResNet(nn.Module):
    def __init__(self, width, blocks):
        super().__init__()
        self.stem, self.bs = CircConv(2, width, 1, 1), nn.BatchNorm2d(width)
        self.blocks = nn.ModuleList([Block(width, *DIL[i % len(DIL)]) for i in range(blocks)])
        self.head = nn.Conv2d(width, 1, 1)
    def forward(self, x):
        x = F.relu(self.bs(self.stem(x)))
        for b in self.blocks: x = b(x)
        return torch.tanh(self.head(x))

def build(arch='tiny'):
    return Net() if ARCHS[arch] is None else ResNet(*ARCHS[arch])

def save(net, arch, path):
    torch.save({'arch': arch, 'state': {k: v.detach().cpu() for k, v in net.state_dict().items()}}, path)

def load(path, map_location='cpu'):
    """老的检查点是 tiny 的 state_dict；新的是 {'arch', 'state'}"""
    z = torch.load(path, map_location=map_location)
    arch, st = (z['arch'], z['state']) if 'arch' in z else ('tiny', z)
    net = build(arch); net.load_state_dict(st); return net, arch

def fold(conv, bn):
    """卷积 + BN（推理时）→ 一个卷积的 (weight, bias)"""
    s = bn.weight / torch.sqrt(bn.running_var + bn.eps)
    w = conv.weight * s[:, None, None, None]
    b = (conv.bias - bn.running_mean) * s + bn.bias
    return w.detach(), b.detach()

def export_res(net, path_json, path_bin):
    """残差网络导出：float32 小端，按顺序 stem、每块 (c1, c2)、head，每层 [weight(cout, cin, 3, 3), bias(cout)]（BN 已折进去）。
    计算：x = relu(stem(x))；每块 x = relu(x + c2(relu(c1(x))))；out = tanh(head(x))"""
    net = net.eval().cpu()
    meta = {'version': 2, 'kind': 'resnet', 'input': [2, 24, 192], 'layers': [], 'head': {}}
    blob = bytearray()
    def put(w, b, cin, cout, dr, da, role):
        meta['layers'].append({'cin': cin, 'cout': cout, 'dr': dr, 'da': da, 'role': role, 'offset': len(blob) // 4})
        blob.extend(struct.pack('<%df' % w.numel(), *w.float().contiguous().view(-1).tolist()))
        blob.extend(struct.pack('<%df' % b.numel(), *b.float().tolist()))
    w, b = fold(net.stem.conv, net.bs); put(w, b, 2, w.shape[0], 1, 1, 'stem')
    for blk in net.blocks:
        for c, bn, role in ((blk.c1, blk.b1, 'res_a'), (blk.c2, blk.b2, 'res_b')):
            w, b = fold(c.conv, bn); put(w, b, w.shape[1], w.shape[0], c.dr, c.da, role)
    w = net.head.weight.detach(); b = net.head.bias.detach()
    meta['head'] = {'cin': w.shape[1], 'offset': len(blob) // 4}
    blob.extend(struct.pack('<%df' % w.numel(), *w.float().view(-1).tolist())); blob.extend(struct.pack('<%df' % b.numel(), *b.float().tolist()))
    meta['floats'] = len(blob) // 4
    open(path_bin, 'wb').write(blob); json.dump(meta, open(path_json, 'w'), indent=1)

def with_radius(x):
    """第二个输入通道：这一行的半径（0–1），让网络知道自己在第几圈"""
    B, _, H, W = x.shape
    r = torch.linspace(0, 1, H, device=x.device).view(1, 1, H, 1).expand(B, 1, H, W)
    return torch.cat([x, r], 1)

def export(net, path_json, path_bin):
    """权重导出：float32 小端，按层顺序 [weight(cout, cin, 3, 3), bias(cout)]…，最后 head"""
    meta = {'version': 1, 'input': [2, 24, 192], 'layers': [], 'head': {}}
    blob = bytearray()
    for (cin, cout, dr, da), m in zip(LAYERS, net.body):
        w = m.conv.weight.detach().float().contiguous().view(-1).tolist(); b = m.conv.bias.detach().float().tolist()
        meta['layers'].append({'cin': cin, 'cout': cout, 'dr': dr, 'da': da, 'offset': len(blob) // 4})
        blob += struct.pack('<%df' % len(w), *w) + struct.pack('<%df' % len(b), *b)
    w = net.head.weight.detach().float().view(-1).tolist(); b = net.head.bias.detach().float().tolist()
    meta['head'] = {'cin': LAYERS[-1][1], 'offset': len(blob) // 4}
    blob += struct.pack('<%df' % len(w), *w) + struct.pack('<%df' % len(b), *b)
    meta['floats'] = len(blob) // 4
    open(path_bin, 'wb').write(blob); json.dump(meta, open(path_json, 'w'), indent=1)
