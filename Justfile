build configuration="debug":
    @bash scripts/package-app.sh {{ quote(configuration) }}

run: build
    @build/Stagefright.app/Contents/MacOS/StagefrightApp

workbench state="inbox.selected":
    @bash scripts/workbench.sh {{ quote(state) }}

workbench-list:
    @cat design/catalog.json
