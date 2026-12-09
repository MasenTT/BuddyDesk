# 扩展像素角色

规范：[像素角色规范 v1](../../docs/PixelCharacters-v1.md)。

## 路径
- `Resources/PixelCharacters/characters/<id>/`：七态透明帧图和角色配置。
- `Resources/PixelCharacters/catalog.json`：当前角色目录。
- `Resources/PixelCharacters/preview.html`：无需服务器的互动预览。
- `tools/pixel-characters/designs.txt`：角色定义，每行 `英文ID|名称|主色|阴影色|轮廓代码|m 特征代码`，类别标题分组。
- `tools/pixel-characters/build.py`：无第三方依赖的 Python 3 帧图生成器。
- `tools/pixel-characters/template.html`：本地互动图鉴的模板。

## 新增
1. 在 `designs.txt` 相应类别中加一行。可先复用合适的轮廓和特征，再调整颜色；需要新特征时，在 `build.py` 的 `petmark` 中增加自己的绘制分支。
2. 在工程根目录运行：

```sh
python3 tools/pixel-characters/build.py dist/pixel-characters
```

3. 打开 `dist/pixel-characters/preview.html` 搜索新角色。检查七态，尤其是已完成叠书和已停止躺下的区别。生成器会验证唯一 ID、唯一角色缩略图、越界、透明、帧尺寸、配置数量和 ZIP 完整性。
4. 确认效果后，将 `dist/pixel-characters/PixelCharacters.zip` 展开到一个新目录，再把新的 `characters/`、`catalog.json`、`preview.html` 和生成的 `README.md` 更新至 `Resources/PixelCharacters/`。旧版继续保留在 Git 历史中。

这里交付的是**源码中的资源及生成流程**，没有把动画接入 BuddyDesk 0.6.3 的界面，也没有改变现有构建脚本的应用打包内容。将来接入时，先做缺失素材回退和可见性验证，再按需把角色资源复制进 `.app`。

运行中使用侧身绘制器。猫、巧克力和试装小人的精确 Demo 帧保存在 running-profile-demo.json；生成器另输出 OfficeTrial-running.png 供原生小人资源目录使用。
