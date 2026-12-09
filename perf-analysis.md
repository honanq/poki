# 手机操作链路性能分析与优化方案

## 当前链路时序分析

### 典型操作的时间开销（单位：ms）

```
tap操作完整链路：
1. settle等待          600ms  (固定延迟)
2. capture截图         150ms  (模拟器) / 800ms (真机)
3. structure读UI树     200ms  (模拟器) / 600ms (真机)
4. 验证稳定性(轮询2次)  2×(100ms间隔 + 200ms读取) = 600ms
----------------------------------------
总计：1550ms (模拟器) / 2600ms (真机)
```

### 已实现优化（3ae3e3b）

**底层并行化**：
- PKReadGate允许screenshot和ui-tree并行执行
- 365倍提速主要来自：避免字符级格式化、避免base64重复转码、并行化底层icli调用

**问题**：上层调用仍然串行，未充分利用底层并行能力

## 识别的主要瓶颈

### 瓶颈1：固定settle延迟（600ms）
**位置**：`src/device.mjs:443`, `src/interaction.mjs` 多处调用
**影响**：每次读屏前都等待600ms，即使UI已稳定
**累积效应**：10次操作 = 6秒浪费

### 瓶颈2：串行capture + structure
**位置**：`src/interaction.mjs:240` readScreen函数
**当前模式**：
```javascript
await ctx.settle();           // 600ms
let seen = await readStructure(ctx, ...);  // 读UI树 200-600ms
// capture在后续才调用
```
**浪费**：未利用底层PKReadGate的并行能力

### 瓶颈3：过度轮询验证
**位置**：`readScreen`中多次`readStructure`调用
**场景**：batch中连续几何坐标操作不需要每次都验证稳定性
**浪费**：`geometricTouches`批量操作间的不必要验证

### 瓶颈4：batch内部settle累积
**位置**：batch执行时每个input前都settle
**场景**：连续tap已知坐标（如相册选择20张照片）
**浪费**：20 × 600ms = 12秒

## 优化方案

### 优化1：智能settle - 自适应等待
**原理**：检查实际经过时间，只补足不足的部分
```javascript
async settle() {
  const elapsed = performance.now() - this.lastInputAt;
  const needed = settleMs - elapsed;
  if (needed > 0) await pause(needed);
}
```
**预期收益**：batch操作中减少50-80%的settle时间

### 优化2：并行读取capture + structure
**原理**：同时发起截图和UI树查询（底层已支持并行）
```javascript
const [frame, structure] = await Promise.all([
  ctx.capture(),
  ctx.structure(0)
]);
```
**预期收益**：每次读屏节省200-600ms（取决于慢的那个）

### 优化3：batch几何操作快速通道
**原理**：batch内连续geometricTouches跳过中间验证
**条件**：
- 在batch上下文中
- 连续的tap/swipe等坐标操作
- 非touchesControl（需要验证效果的操作）

**预期收益**：batch内部操作减少60%的读屏次数

### 优化4：扩展structure缓存窗口
**原理**：justReadMs从500ms提升到800ms
**场景**：快速连续操作时复用最近的structure结果
**预期收益**：减少10-20%的accessibility查询

## 预期总体提升

**单次操作**：1550ms → 950ms（模拟器）/ 2600ms → 1800ms（真机）
**batch 10次tap**：15.5s → 6s（模拟器）/ 26s → 12s（真机）
**提升幅度**：60-70%

## 风险与权衡

### 风险1：settle不足导致操作失败
**缓解**：保留最小settle时间（200ms），只优化过度等待

### 风险2：并行读取的orientation不一致
**缓解**：已有axRootOrientation检查机制，保持该验证

### 风险3：缓存失效导致元素定位错误
**缓解**：justReadMs扩展有限，touchesControl仍强制刷新
