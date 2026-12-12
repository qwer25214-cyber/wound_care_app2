#!/usr/bin/env python3
"""
純 ONNX 輕量傷口區域劃分腳本（免裝 PyTorch / Ultralytics，低記憶體電腦專用）

特色：
1. 直接使用 onnxruntime + OpenCV 執行 ml_models/export/wound_seg.onnx（512x512）。
2. 自動支援中文 Windows 檔案路徑。
3. 內建「傷口內部孔洞填補（Hole Filling）」，避免藍色周遭皮膚環帶滲入傷口中央。
4. 以連通區塊各自計算質心（並標示最大主傷口質心），避免多處傷口時中心點飄到空白處。

使用方式：
    C:\\Python314\\python.exe ml_models\\segment_wound_onnx.py 傷口照片.jpg
    C:\\Python314\\python.exe ml_models\\segment_wound_onnx.py 傷口照片.jpg --conf 0.30 --out result.png
"""
from __future__ import annotations

import argparse
import time
from pathlib import Path

import cv2
import numpy as np
import onnxruntime as ort


def imread_unicode(path: Path) -> np.ndarray:
    data = np.fromfile(str(path), dtype=np.uint8)
    img = cv2.imdecode(data, cv2.IMREAD_COLOR)
    if img is None:
        raise ValueError(f"無法讀取圖片: {path}")
    return img


def imwrite_unicode(path: Path, img: np.ndarray) -> None:
    ext = path.suffix or ".png"
    ok, buf = cv2.imencode(ext, img)
    if not ok:
        raise RuntimeError(f"無法編碼輸出圖片: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    buf.tofile(str(path))


def letterbox(
    img: np.ndarray, new_shape: int = 512, color=(114, 114, 114)
) -> tuple[np.ndarray, float, tuple[int, int]]:
    h, w = img.shape[:2]
    scale = min(new_shape / h, new_shape / w)
    new_w, new_h = int(round(w * scale)), int(round(h * scale))
    dw = (new_shape - new_w) / 2.0
    dh = (new_shape - new_h) / 2.0

    resized = cv2.resize(img, (new_w, new_h), interpolation=cv2.INTER_LINEAR)
    top, bottom = int(round(dh - 0.1)), int(round(dh + 0.1))
    left, right = int(round(dw - 0.1)), int(round(dw + 0.1))
    padded = cv2.copyMakeBorder(
        resized, top, bottom, left, right, cv2.BORDER_CONSTANT, value=color
    )
    return padded, scale, (left, top)


def sigmoid(x: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-np.clip(x, -60.0, 60.0)))


def fill_mask_holes(mask_u8: np.ndarray) -> np.ndarray:
    """填滿傷口遮罩內部孔洞，避免周遭皮膚環帶滲入傷口中央。"""
    if not np.any(mask_u8 > 0):
        return mask_u8
    binary = (mask_u8 > 0).astype(np.uint8) * 255
    contours, _ = cv2.findContours(binary, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    filled = np.zeros_like(binary)
    cv2.drawContours(filled, contours, -1, 255, thickness=cv2.FILLED)
    return filled


def run_wound_segmentation(
    session: ort.InferenceSession,
    img_bgr: np.ndarray,
    conf_thres: float = 0.35,
    iou_thres: float = 0.45,
    imgsz: int = 512,
    fill_holes: bool = True,
):
    h, w = img_bgr.shape[:2]
    padded, scale, (pad_x, pad_y) = letterbox(img_bgr, new_shape=imgsz)

    rgb = cv2.cvtColor(padded, cv2.COLOR_BGR2RGB).astype(np.float32) / 255.0
    blob = np.transpose(rgb, (2, 0, 1))[None, ...]

    input_name = session.get_inputs()[0].name
    t0 = time.perf_counter()
    output0, output1 = session.run(None, {input_name: blob})
    elapsed_ms = (time.perf_counter() - t0) * 1000.0

    # output0: [1, 37, N] -> [N, 37] (cx, cy, bw, bh, score, 32 mask coeffs)
    preds = output0[0].T
    scores = preds[:, 4]
    keep = scores >= conf_thres
    preds = preds[keep]
    scores = scores[keep]

    combined_mask = np.zeros((h, w), dtype=np.uint8)
    detections: list[dict] = []

    if len(preds) > 0:
        cx, cy, bw, bh = preds[:, 0], preds[:, 1], preds[:, 2], preds[:, 3]
        x1 = cx - bw / 2.0
        y1 = cy - bh / 2.0
        boxes_xywh = np.stack([x1, y1, bw, bh], axis=1).tolist()

        nms_idx = cv2.dnn.NMSBoxes(
            boxes_xywh, scores.tolist(), score_threshold=conf_thres, nms_threshold=iou_thres
        )
        if len(nms_idx) > 0:
            idxs = np.array(nms_idx).reshape(-1)
            protos = output1[0]  # [32, mh, mw]
            _, mh, mw = protos.shape
            protos_flat = protos.reshape(32, -1)

            for i in idxs:
                score = float(scores[i])
                bx1, by1, bx2, by2 = (
                    float(x1[i]),
                    float(y1[i]),
                    float(x1[i] + bw[i]),
                    float(y1[i] + bh[i]),
                )
                coeff = preds[i, 5:]
                raw_mask = sigmoid(coeff @ protos_flat).reshape(mh, mw)
                mask_in_net = cv2.resize(
                    raw_mask, (imgsz, imgsz), interpolation=cv2.INTER_LINEAR
                )

                # 僅保留預測框內的遮罩
                ix1 = max(0, min(imgsz, int(np.floor(bx1))))
                iy1 = max(0, min(imgsz, int(np.floor(by1))))
                ix2 = max(0, min(imgsz, int(np.ceil(bx2))))
                iy2 = max(0, min(imgsz, int(np.ceil(by2))))
                cropped = np.zeros((imgsz, imgsz), dtype=np.float32)
                cropped[iy1:iy2, ix1:ix2] = mask_in_net[iy1:iy2, ix1:ix2]

                # 還原 letterbox 回到原始圖片尺寸
                unpad_h = int(round(h * scale))
                unpad_w = int(round(w * scale))
                unpadded = cropped[pad_y : pad_y + unpad_h, pad_x : pad_x + unpad_w]
                mask_orig = cv2.resize(unpadded, (w, h), interpolation=cv2.INTER_LINEAR)
                bin_mask = (mask_orig > 0.5).astype(np.uint8) * 255
                combined_mask = np.maximum(combined_mask, bin_mask)

                ox1 = int(np.clip(round((bx1 - pad_x) / scale), 0, w - 1))
                oy1 = int(np.clip(round((by1 - pad_y) / scale), 0, h - 1))
                ox2 = int(np.clip(round((bx2 - pad_x) / scale), 0, w - 1))
                oy2 = int(np.clip(round((by2 - pad_y) / scale), 0, h - 1))
                detections.append({"conf": score, "bbox": (ox1, oy1, ox2, oy2)})

    if fill_holes:
        combined_mask = fill_mask_holes(combined_mask)

    return combined_mask, detections, elapsed_ms


def draw_wound_visualization(
    img_bgr: np.ndarray, mask_u8: np.ndarray, ring_ratio: float = 0.06
):
    """畫出傷口紅色遮罩、各區塊獨立黃色質心，以及不滲入內部的藍色周遭皮膚環帶。"""
    h, w = img_bgr.shape[:2]
    vis = img_bgr.copy()
    mask_bin = (mask_u8 > 0).astype(np.uint8) * 255

    ring_px = max(12, int(min(h, w) * ring_ratio))
    kernel = cv2.getStructuringElement(
        cv2.MORPH_ELLIPSE, (ring_px * 2 + 1, ring_px * 2 + 1)
    )
    dilated = cv2.dilate(mask_bin, kernel, iterations=1)
    ring_bin = cv2.bitwise_and(dilated, cv2.bitwise_not(mask_bin))

    # 藍色周遭皮膚環帶
    if np.any(ring_bin > 0):
        blue = np.full_like(vis, (255, 130, 0))
        idx = ring_bin > 0
        vis[idx] = cv2.addWeighted(vis[idx], 0.55, blue[idx], 0.45, 0)
        outer_cnts, _ = cv2.findContours(
            dilated, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE
        )
        cv2.drawContours(vis, outer_cnts, -1, (255, 160, 0), 2)

    # 傷口紅色遮罩與各連通區塊質心（主傷口優先）
    centroids: list[tuple[int, int]] = []
    if np.any(mask_bin > 0):
        red = np.full_like(vis, (0, 0, 255))
        idx = mask_bin > 0
        vis[idx] = cv2.addWeighted(vis[idx], 0.52, red[idx], 0.48, 0)
        wound_cnts, _ = cv2.findContours(
            mask_bin, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE
        )
        cv2.drawContours(vis, wound_cnts, -1, (0, 0, 255), 2)

        # 依面積由大到小排序，確保第一個質心是主傷口
        sorted_cnts = sorted(wound_cnts, key=cv2.contourArea, reverse=True)
        r_outer = max(6, int(min(h, w) * 0.022))
        r_inner = max(4, int(min(h, w) * 0.015))
        for cnt in sorted_cnts:
            if cv2.contourArea(cnt) < 16:
                continue
            m = cv2.moments(cnt)
            if m["m00"] > 0:
                cx, cy = int(m["m10"] / m["m00"]), int(m["m01"] / m["m00"])
                centroids.append((cx, cy))
                cv2.circle(vis, (cx, cy), r_outer, (0, 0, 0), -1)
                cv2.circle(vis, (cx, cy), r_inner, (0, 255, 255), -1)

    return vis, centroids, ring_bin


def main() -> None:
    parser = argparse.ArgumentParser(
        description="純 ONNX 輕量傷口區域劃分工具（含孔洞填補與周遭環帶）"
    )
    parser.add_argument("image", type=str, help="輸入傷口圖片路徑")
    parser.add_argument(
        "--model",
        type=str,
        default=str(Path(__file__).resolve().parent / "export" / "wound_seg.onnx"),
        help="ONNX 分割模型路徑",
    )
    parser.add_argument(
        "--conf", type=float, default=0.35, help="信心度門檻 (預設: 0.35，依驗證集實測最佳化)"
    )
    parser.add_argument(
        "--ring-ratio",
        type=float,
        default=0.06,
        help="周遭皮膚環帶寬度比例 (預設: 0.06)",
    )
    parser.add_argument(
        "--no-fill-holes",
        action="store_true",
        help="停用傷口內部孔洞填補",
    )
    parser.add_argument("--out", type=str, default=None, help="輸出結果圖路徑")
    args = parser.parse_args()

    img_path = Path(args.image)
    model_path = Path(args.model)
    if not img_path.exists():
        raise FileNotFoundError(f"找不到圖片: {img_path}")
    if not model_path.exists():
        raise FileNotFoundError(f"找不到模型: {model_path}")

    session = ort.InferenceSession(str(model_path), providers=["CPUExecutionProvider"])
    img_bgr = imread_unicode(img_path)

    mask, detections, elapsed_ms = run_wound_segmentation(
        session,
        img_bgr,
        conf_thres=args.conf,
        fill_holes=not args.no_fill_holes,
    )
    vis, centroids, ring_bin = draw_wound_visualization(
        img_bgr, mask, ring_ratio=args.ring_ratio
    )

    wound_area_pct = float((mask > 0).mean() * 100.0)
    ring_area_pct = float((ring_bin > 0).mean() * 100.0)
    max_conf = max((d["conf"] for d in detections), default=0.0)

    out_path = (
        Path(args.out)
        if args.out
        else Path(__file__).resolve().parent
        / "outputs"
        / f"{img_path.stem}_seg.png"
    )
    imwrite_unicode(out_path, vis)

    print("=== 傷口區域劃分完成 (ONNX CPU) ===")
    print(f"推論耗時: {elapsed_ms:.1f} ms")
    print(f"偵測到傷口區塊數: {len(centroids)} (最高信心度: {max_conf:.2f})")
    print(f"傷口面積佔比: {wound_area_pct:.2f}% | 周遭環帶面積佔比: {ring_area_pct:.2f}%")
    print(f"主傷口質心座標: {centroids[0] if centroids else None}")
    print(f"輸出視覺化圖片: {out_path}")


if __name__ == "__main__":
    main()
