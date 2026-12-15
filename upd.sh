#!/bin/sh
# render the blog and copy it into the perl11.github.io site repo
BLOG=~/Documents/perl11-blog
SITE=~/Documents/perl11.github.io
cd $BLOG || exit 1
hugo || exit 1
#broken with 0.20, fixed in 0.59
#sed -i 's,"/page,"/blog/page,' public/*.html

echo $SITE/blog/
cd $SITE/blog/ || exit 1
rsync -avz $BLOG/public/* .
git status
echo "cd $SITE/; git status"
