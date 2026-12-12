#!/usr/bin/env python3
"""
傷口 AI 兩階段電腦端推論腳本 (傷口區域分割 + 壓傷分期分類)

安裝套件:
    pip install ultralytics opencv-python onnxruntime

使用方式:
    python local_infer.py path/to/wound.jpg
    python local_infer.py path/to/wound.jpg --backend pt --out result.png
"""
import argparse
from pathlib import Path
import cv2
import numpy as np
from ultralytics import YOLO


def draw_wound_visualization(img_bgr: np.ndarray, mask_u8: np.ndarray, ring_ratio: float = 0.06):
    """畫出傷口紅色遮罩/輪廓 + 黃色質心 + 藍色周遭皮膚環帶。"""
    h, w = img_bgr.shape[:2]
    vis = img_bgr.copy()
    mask_bin = (mask_u8 > 0).astype(np.uint8) * 255

    ring_px = max(12, int(min(h, w) * ring_ratio))
    kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (ring_px * 2 + 1, ring_px * 2 + 1))
    dilated = cv2.dilate(mask_bin, kernel, iterations=1)
    ring_bin = cv2.bitwise_and(dilated, cv2.bitwise_not(mask_bin))

    # 藍色周遭皮膚環帶
    if np.any(ring_bin > 0):
        blue = np.full_like(vis, (255, 120, 0))
        idx = ring_bin > 0
        vis[idx] = cv2.addWeighted(vis[idx], 0.55, blue[idx], 0.45, 0)
        outer_cnts, _ = cv2.findContours(dilated, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        cv2.drawContours(vis, outer_cnts, -1, (255, 150, 0), 2)

    # 傷口紅色遮罩、輪廓與黃色質心
    centroid = None
    if np.any(mask_bin > 0):
        red = np.full_like(vis, (0, 0, 255))
        idx = mask_bin > 0
        vis[idx] = cv2.addWeighted(vis[idx], 0.50, red[idx], 0.50, 0)
        wound_cnts, _ = cv2.findContours(mask_bin, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        cv2.drawContours(vis, wound_cnts, -1, (0, 0, 255), 2)

        m = cv2.moments(mask_bin)
        if m["m00"] > 0:
            cx, cy = int(m["m10"] / m["m00"]), int(m["m01"] / m["m00"])
            centroid = (cx, cy)
            r_outer = max(6, int(min(h, w) * 0.024))
            r_inner = max(4, int(min(h, w) * 0.017))
            cv2.circle(vis, centroid, r_outer, (0, 0, 0), -1)
            cv2.circle(vis, centroid, r_inner, (0, 255, 255), -1)

    return vis, centroid


def draw_banner(img: np.ndarray, text: str):
    """自適應圖片寬度於左上角繪製標籤橫幅，避免文字裁切。"""
    h, w = img.shape[:2]
    font = cv2.FONT_HERSHEY_SIMPLEX
    thickness = max(1, int(round(w / 500)))
    (tw0, th0), _ = cv2.getTextSize(text, font, 1.0, thickness)
    scale = min(0.85, max(0.35, (w - 24) / max(tw0, 1)))
    (tw, th), baseline = cv2.getTextSize(text, font, scale, thickness)
    pad = 6
    cv2.rectangle(img, (4, 4), (min(w - 4, 4 + tw + pad * 2), 4 + th + baseline + pad * 2), (0, 0, 0), -1)
    cv2.putText(img, text, (4 + pad, 4 + th + pad), font, scale, (255, 255, 255), thickness, cv2.LINE_AA)


def main():
    parser = argparse.ArgumentParser(description="傷口分割 + 壓傷分期電腦端推論工具")
    parser.add_argument("image", type=str, help="輸入圖片路徑")
    parser.add_argument("--backend", choices=["onnx", "pt"], default="onnx", help="模型格式 (預設: onnx)")
    parser.add_argument("--conf", type=float, default=0.25, help="傷口分割信心度門檻 (預設: 0.25)")
    parser.add_argument("--out", type=str, default=None, help="視覺化輸出圖片路徑")
    args = parser.parse_args()

    base_dir = Path(__file__).resolve().parent
    img_path = Path(args.image)
    if not img_path.exists():
        raise FileNotFoundError(f"找不到圖片: {img_path}")

    seg_path = base_dir / ("wound_seg.onnx" if args.backend == "onnx" else "wound_seg_best.pt")
    cls_path = base_dir / ("piid_stage.onnx" if args.backend == "onnx" else "piid_stage_best.pt")

    img_bgr = cv2.imread(str(img_path))
    if img_bgr is None:
        raise ValueError(f"無法讀取圖片: {img_path}")
    h, w = img_bgr.shape[:2]

    # 階段一：傷口區域分割
    seg_model = YOLO(str(seg_path), task="segment")
    seg_res = seg_model.predict(source=img_bgr, imgsz=512, conf=args.conf, verbose=False)[0]
    combined_mask = np.zeros((h, w), dtype=np.uint8)
    if seg_res.masks is not None and len(seg_res.masks.data) > 0:
        for m in seg_res.masks.data.cpu().numpy():
            m_rs = cv2.resize(m, (w, h), interpolation=cv2.INTER_LINEAR)
            combined_mask = np.maximum(combined_mask, (m_rs > 0.5).astype(np.uint8) * 255)

    vis, centroid = draw_wound_visualization(img_bgr, combined_mask)
    area_pct = float((combined_mask > 0).mean() * 100.0)

    # 階段二：壓傷分期分類
    cls_model = YOLO(str(cls_path), task="classify")
    cls_res = cls_model.predict(source=img_bgr, imgsz=224, verbose=False)[0]
    probs = cls_res.probs.data.cpu().numpy()
    names = cls_res.names
    order = np.argsort(-probs)
    top_name = names[int(order[0])]
    top_prob = float(probs[int(order[0])])

    draw_banner(vis, f"{top_name}: {top_prob * 100:.1f}% | Area: {area_pct:.1f}%")

    out_path = Path(args.out) if args.out else img_path.with_name(f"{img_path.stem}_result.png")
    cv2.imwrite(str(out_path), vis)

    print(f"=== 推論完成 ({args.backend.upper()}) ===")
    print(f"輸入圖片: {img_path}")
    print(f"視覺化結果: {out_path}")
    print(f"傷口面積佔比: {area_pct:.2f}% | 質心座標: {centroid}")
    print("壓傷分期預測機率:")
    for idx in order:
        print(f"  - {names[int(idx)]}: {float(probs[int(idx)]) * 100:.2f}%")


if __name__ == "__main__":
    main()
