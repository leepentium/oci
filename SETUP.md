# 在 GitHub Actions 上跑抢注

## 为什么可行

Ubuntu runner 自带 `openssl`、`jq`、`curl`，`claim.sh` 直接可用，无需安装任何东西。
每次运行约 20–30 秒，抢到即停止。

## 一、准备仓库

1. 在 GitHub 新建一个仓库（建议名字 `oci-arm-claim`）
2. 把本目录内容推到仓库根目录，结构应为：

```
repo/
├── .github/workflows/claim.yml
└── claim.sh
```

```bash
git init
git add .
git commit -m "oci arm claim"
git branch -M main
git remote add origin https://github.com/<你的用户名>/oci-arm-claim.git
git push -u origin main
```

## 二、添加 Secrets

仓库 → Settings → Secrets and variables → Actions → New repository secret

| Secret | 值 |
|---|---|
| `OCI_API_KEY_B64` | 私钥的 base64（见下方生成命令）|
| `OCI_TENANCY_OCID` | `ocid1.tenancy.oc1..aaaaaaaamguykvvdytiaokulntrbovjjethsw6mvi35is6shliye52uulbdq` |
| `OCI_USER_OCID` | `ocid1.user.oc1..aaaaaaaa3tciwukjsucuwldh27srw5h5wxzhu537cbnalizho2swzzg3qgsq` |
| `OCI_FINGERPRINT` | `52:ab:70:dd:25:02:c3:b5:b6:69:f2:4e:2f:55:09:a8` |

生成 base64 并直接复制到剪贴板（在**你自己的**终端执行，不要粘贴到聊天里）：

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("D:\Work\DSH\oracle-claim\oci_api_key.pem")) | Set-Clipboard
```

> 用 base64 而不是原始 PEM，是为了避免多行内容在粘贴时被压成一行。

## 三、验证

Actions 页面 → `oci-arm-claim` → **Run workflow** 手动触发一次。

日志里应看到：

```
key bytes: 1704
... RETRY no_capacity
```

如果看到 `Auth failed`，检查 4 个 Secret 是否填对（尤其 fingerprint 的小写十六进制）。

## 四、免费额度（重要）

**GitHub 按每个 job 计费，且不足 1 分钟按 1 分钟算。** 所以：

| 仓库可见性 | cron 间隔 | 每月消耗 | 结论 |
|---|---|---|---|
| 私有 | 5 分钟 | ~8640 分钟 | ❌ 远超 2000 免费额度 |
| 私有 | 10 分钟 | ~4320 分钟 | ❌ 仍超额 |
| 私有 | **30 分钟** | ~1440 分钟 | ✅ 可用 |
| **公开** | 5 分钟 | 0（公开仓库不计费）| ✅ 推荐 |

**推荐：公开仓库 + 5 或 10 分钟间隔。** 公开只暴露 OCID 这类标识符，API 私钥在 Secrets 里不会泄露。
若要私有仓库，把 `claim.yml` 里的 cron 改成 `*/30 * * * *`。

## 五、已知限制

- **cron 不保证准时**：GitHub 的高峰期常见延迟 5–15 分钟，偶尔整次跳过
- **60 天无活动会自动停用**定时工作流（仓库有提交或手动运行一次即可恢复）
- 单次创建请求失败不会重试，靠下一次 cron；同一个 `DISPLAY_NAME` 已存在时会自动跳过，避免重复创建

## 六、和本地/服务器的关系

| 方案 | 优点 | 缺点 |
|---|---|---|
| 本机计划任务 | 无消耗、延迟低 | 关机/休眠即停 |
| 云服务器 timer | 7×24 不间断 | 机器本身会失联（今天已三次）|
| GitHub Actions | 稳定、无需自建 | cron 有延迟、按分钟计费 |

**建议三者只开一个**，同时开多个会互相触发 OCI 限流（`TooManyRequests`，冷却 20 分钟），反而降低成功率。
