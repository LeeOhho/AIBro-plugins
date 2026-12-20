# 谷歌翻译

微应用只分发声明。打开时只准备语言和输入位置。用户决定送译前不把原文放入请求。双语模板均在离线夹具中验证，不访问翻译服务。

- 权限 `ui.webView` 由基座在隔离容器内加载允许的翻译站点。
- 回归 `test_draft_and_destinations` 两种语言的初始请求均不含正文，来源和语言方向必须明确。
- 回归 `test_explicit_text_round_trip` 送译时换行、中文、符号只进入一个 text 参数，不能改写目的地。
- 回归 `test_css_is_current` 声明与分模块样式一致且受体积和语法约束。
- 回归 `test_manifest_only` 保持 380pt 宽、367pt 有效内容区的弹层、零可执行文件、无额外权限。

- 回归 `test_styles_reject_external_resources_and_invalid_structure` 打包前拒绝会加载外部资源的样式、空字节与错配括号，保留引号内的合法文本。
- 回归 `test_result_can_be_selected_without_an_extra_source_or_clipboard_prompt` 两端共用原生输入区，网页只展示可选取的结果。识字交接只更新草稿，不读剪贴板，不发送。
- 回归 `test_translation_result_selectors_and_two_directions` 选择区域限定在译文容器内。两个方向须与实际提交参数一致，换向不发出请求，替换未发送的草稿可撤销。
