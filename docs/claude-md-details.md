# CLAUDE.md から移した詳細

`CLAUDE.md` から原文のまま移した内容。

## 利用側の参照方法

```yaml
uses: Fandhe-AI/actions/post-comment@latest
```

reusable workflow も同様に `@latest` で参照する:

```yaml
uses: Fandhe-AI/actions/.github/workflows/pages-deploy.yml@latest
```

`crates-release` の reusable workflow も例外なく `@latest` で参照する。2026-12-06 に設けた「40 桁のコミット SHA で
固定する」例外は、2026-12-11 にオーナー判断で撤回した（理由は「Fandhe-AI org のものは安全とする」。
`docs/crates-release.md` §7.2）。固定を残すのは第三者の action だけである。
