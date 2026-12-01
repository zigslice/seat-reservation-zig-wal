# 可核查参考结果

这些是经过校验的合成用户数据，供独立复现与对照；没有主机名、本机绝对路径、原始进程日志、WAL 或二进制。

## 本仓库最终 Zig 实测

- [strict 3 万用户](zig-strict-30k.json)：12.542 秒，256 活跃用户。
- [sample 3 万用户](zig-sample-30k.json)：12.807 秒，256 活跃用户。
- [strict 10 万用户](zig-strict-100k.json)：50.451 秒，256 活跃用户。
- [sample 300 万用户](zig-sample-3m.json)：18.270 秒，16384 活跃用户。

服务端和客户端均由 Zig 0.16.0 ReleaseSafe 构建，各 4 个 I/O 工作线程、256 TCP 连接；服务直连，不经过 Caddy。机器为 Apple M1 Max、10 核、32 GiB，背景应用未隔离。全部尝试等待至少 100ms。

本仓库结果保留完整稀疏直方图桶，可以重算分位数；桶宽最多约 1.56%，采用桶上界。每种接口与成功用户的样本数已与计数核对。`recovery_audit` 与 `server_audit` 一致；`source_result_sha256` 是本机原始 result.json 的哈希，增加归档上下文后的本文件哈希会不同。源码、资源和二进制指纹以各轮 `reference_context` 为准。

开发与复测证据：

- [sample 300 万优化前](zig-sample-3m-before-batching.json)：29.616 秒。
- [strict 10 万独立有效复测](zig-strict-100k-repeat-check.json)：50.604 秒。

一次开发期 strict 10 万测试在列表阶段提前 EOF，`valid=false`，没有当作性能成绩；根因仍待确认。大响应并发慢读测试及两轮有效规模测试通过，不代表该问题已被证明修复。失败与排除情况见主 README。

归档工具：

```sh
python3 scripts/archive_result.py results/<本轮标识> benchmarks/reference/my-result.json
make report RESULT=benchmarks/reference/zig-strict-100k.json
```

## 历史 Go+Caddy 对照

这些数据来自公开项目 [zigslice/seat-reservation-go-wal 的 a88575a 提交](https://github.com/zigslice/seat-reservation-go-wal/tree/a88575aa3b3fde1381aff0a9b5581805fe48ce9c/benchmarks/reference)，本轮没有重新运行 Go 版。

- [Go strict 3 万](go-strict-30k.json)
- [Go sample 3 万](go-sample-30k.json)
- [Go strict 10 万](go-strict-100k.json)
- [Go sample 300 万](go-sample-3m.json)

每份附上公开文件的来源、提交和原始哈希；Go 原摘要未保留直方图桶。它们已复制到本仓库供阅读，不要求存在旁边的 Go checkout。

两种实现的 HTTP 引擎、Caddy 入口、客户端与调度不同，测试时间不同，后台负载未隔离，不能据此单独判断语言的性能。sample 改变了原作业的列表协议，其成绩不能计入全量列表排名。
