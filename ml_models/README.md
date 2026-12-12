# Wound Care AI 模型實驗區（分支：`wound-ml`）

此資料夾存放於 Google Colab 訓練完成的傷口 AI 模型與電腦端輕量測試工具。
為避免大型二進位檔案撐大 Git 儲存庫，`.pt`、`.onnx`、`.tflite` 與 `.zip` 權重檔皆已於 `.gitignore` 中忽略，僅追蹤腳本與說明文件。

## 模型檔案說明（位於 `ml_models/export/`）

| 檔案 | 用途 | 說明 |
| :--- | :--- | :--- |
| `wound_seg.onnx` | **傷口區域劃分（電腦輕量推論用）** | 以 FUSeg 訓練 50 輪之 `yolo11n-seg`（輸入 512×512） |
| `wound_seg_best.pt` | **傷口區域劃分（原始可微調權重）** | 日後補標壓傷資料回 Colab 微調或轉手機 `.tflite` 用 |
| `piid_stage.onnx` / `piid_stage_best.pt` | 壓傷分期分類（暫存，後續優化） | 以 PIID 訓練之 `yolo11n-cls`（輸入 224×224） |
| `wound_seg_results.png` | 傷口分割訓練曲線與指標 | `Mask mAP50 ≈ 0.88`、`Precision ≈ 0.91`、`Recall ≈ 0.83` |
| `piid_seg_preview.png` | 跨資料集壓傷切割預覽 | 以 FUSeg 模型直接測試 PIID Stage 1–4 壓傷圖 |

## 本機電腦測試傷口區域劃分（純 ONNX，免裝 PyTorch）

使用 `segment_wound_onnx.py`（已修正傷口內部孔洞填補與主傷口質心定位）：

```powershell
C:\Python314\python.exe ml_models\segment_wound_onnx.py <圖片路徑>
```

進階參數：
- `--conf 0.35`：偵測信心門檻（預設 `0.35`，為 200 張 FUSeg 驗證集實測最佳平衡點）
- `--ring-ratio 0.06`：周遭皮膚環帶寬度比例（預設 `0.06`）
- `--no-fill-holes`：停用傷口內部孔洞填補（預設啟用，避免藍色環帶滲入傷口內部）
- `--out output.png`：指定輸出結果圖路徑
