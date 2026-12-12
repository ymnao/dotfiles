# 夜間ランナーの結果を朝に確かめて公開する (#567)。
# scripts/night-publish.sh の場所は、~/.config/fish の symlink の先 (dotfiles) から求める
set -l night_publish (path resolve (status dirname)/../../scripts/night-publish.sh)
function night-publish -V night_publish --description '夜間ランナーの結果を確かめて GitHub に公開する'
    bash $night_publish $argv
end
