# ukadoc-mcp

MCP server for SSP ukadoc documentation.

## 功能

- `search_ukadoc`: Search ukadoc documentation for sakura script functions and properties
- `get_ukadoc_page`: Get a specific page from ukadoc documentation
- `list_ukadoc_categories`: List all available categories in ukadoc documentation

## 安装

```bash
npm install
npm run build
```

## 使用

在 Claude Desktop 或其他 MCP 客户端中配置：

```json
{
  "mcpServers": {
    "ukadoc-mcp": {
      "command": "node",
      "args": ["/path/to/ukadoc-mcp/dist/index.js"]
    }
  }
}
```

## 参考 URL

- https://ukatech.shillest.net/ukadoc-spec/
- https://ssp.shillest.net/
- http://usada.sakura.vg/contents/specification.html
- http://crow.aqrs.jp/reference/all/
- https://www.ooyashima.net/db/

## Ourin のローカル窓口

`npm run build` で `dist/ourin.js` も生成します。MCPクライアントの設定例です。リポジトリと `Ourin.app` のパスは、使用するビルドの絶対パスに置き換えてください。

```json
{
  "mcpServers": {
    "ourin": {
      "command": "node",
      "args": ["/absolute/path/to/Ourin/ukadoc-mcp/dist/ourin.js"],
      "env": {
        "OURIN_MCP_APP": "/Applications/Ourin.app/Contents/MacOS/Ourin",
        "OURIN_MCP_NAR_DIRECTORY": "/absolute/path/to/Downloads"
      }
    }
  }
}
```

| ツール | 動作 |
| --- | --- |
| `ourin_preview_script` | `script` を本体のパーサーに渡し、表示される文字列とトークン数を返します。制御コマンドの実行と変数展開は省きます。 |
| `ourin_inspect_nar` | 設定したフォルダ直下の `filename` を一時展開し、パッケージ種別、設置先名、付属コンポーネントなどを返します。設置先には書き込みません。 |
| `ourin_status` | 既存のローカル SSTP HTTP リスナーから、Ourin のバージョンと稼働中ゴースト名を取得します。Ourin 側でリスナーが利用可能なときに使えます。既定は `127.0.0.1:9801` で、ポートは `OURIN_MCP_SSTP_PORT` で指定できます。 |
