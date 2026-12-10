build configuration="debug":
    @bash scripts/package-app.sh {{ quote(configuration) }}

run: build
    @build/Stagefright.app/Contents/MacOS/StagefrightApp
