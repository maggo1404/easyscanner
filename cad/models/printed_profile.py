"""Printed stand-in for the 16 x 13 x 1.5 mm aluminium U profile, the scanner's frame.

The outside is the aluminium profile's, so the snap-on channels (phone clamp base,
ball_mount clip) fit unchanged. Inside, it is solid except for a U-shaped pocket at the laser
end, where flange_clip slides on: plastic is far softer than aluminium, so material goes
wherever nothing has to reach in. The pocket's walls are twice as thick as the aluminium ones, which
needs flange_clip built with its PRINTED parameters. The pocket's end is the clip's stop.

Coordinates: as flange_clip's profile frame turned over: length along Y, pocket open to +Z and to
the +Y end, web on z=0. Printed as built, no supports.
"""
import cadquery as cq

PARAMS = {
    'length': {'default': 120.0, 'min': 80.0, 'max': 240.0, 'step': 1.0},
    'width': {'default': 16.0, 'min': 15.6, 'max': 16.2, 'step': 0.05},
    'height': {'default': 13.0, 'min': 12.6, 'max': 13.2, 'step': 0.05},
    'flange': {'default': 3.0, 'min': 1.5, 'max': 3.5, 'step': 0.1},
    'web': {'default': 3.0, 'min': 1.5, 'max': 3.0, 'step': 0.1},      # flange_clip's jaw stops 3.5 under the top
    'pocket': {'default': 45.0, 'min': 30.0, 'max': 120.0, 'step': 1.0},   # the clip is 30 long; 39.5 is its place in the assembly
}
END = 0.8       # chamfer of the end faces, the lead-in for sliding parts on
ROOT = 0.4      # 45 deg fillet between web and flange, clear of the clip's jaw


def build(p):
    L, W, H, w, z = p['length'], p['width'], p['height'], p['width'] / 2 - p['flange'], p['web']
    # sides and top of both ends; the bed edges stay sharp
    body = cq.Workplane('XY').box(W, L, H, centered=(True, True, False)).edges('|Z or (|X and >Z)').chamfer(END)
    plane = cq.Plane(origin=(0, L / 2 + 1, 0), xDir=(1, 0, 0), normal=(0, -1, 0))
    pocket = (cq.Workplane(plane).polyline([(-w, H + 1), (-w, z + ROOT), (-w + ROOT, z), (w - ROOT, z),
                                            (w, z + ROOT), (w, H + 1)]).close().extrude(p['pocket'] + 1))
    return body.cut(pocket).val()
