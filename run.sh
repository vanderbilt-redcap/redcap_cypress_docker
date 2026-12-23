#!/usr/bin/env bash

set -e

if [ ! -d "redcap_cypress" ]; then
    git clone git@github.com:vanderbilt-redcap/redcap_cypress.git
    git clone git@github.com:vanderbilt-redcap/redcap_docker.git

    #Move Base Configurations for Cypress
    cp ./redcap_cypress/cypress.config.js.example ./redcap_cypress/cypress.config.js
    awk '{ gsub(/"temp_folder": ".*",/, "\"temp_folder\": \"/var/www/html/temp\","); print }' ./redcap_cypress/cypress.env.json.example > ./redcap_cypress/cypress.env.json

    #Install the REDCap RSVC repository so automated feature tests can run
    cd redcap_cypress
    git clone git@github.com:vanderbilt-redcap/redcap_rsvc.git
    cd ..
fi

cypressBranch=`git -C redcap_cypress branch --show-current`
if [[ $cypressBranch == 'dev' ]]; then
    redcapVersion=99.99.99
else
    redcapVersion=`cat redcap_cypress/cypress.env.json.example|grep redcap_version|cut -d'"' -f 4`
fi 

redcapSourcePath="redcap_source/redcap_v$redcapVersion"
if [[ $cypressBranch == 'dev' ]]; then
    if [ ! -d $redcapSourcePath ]; then
        echo
        echo Cloning the REDCap source repo.  If this fails with a permissions error, you will need to email redcap@vumc.org.
        echo Include your GitHub username and request read-only access to https://github.com/vanderbilt-redcap/redcap
        git clone git@github.com:vanderbilt-redcap/redcap.git --depth=1 $redcapSourcePath
    else
        if [ ! -d $redcapSourcePath.git ]; then
            # Move the .git dir elsewhere so that the 'docker cp' command is faster
            # This is called here rather than after clone to cover both new and existing checkouts
            mv $redcapSourcePath/.git $redcapSourcePath.git
        fi

        echo Pulling the latest REDCap changes from GitHub...
        cd $redcapSourcePath
        git --git-dir=../../$redcapSourcePath.git pull
        cd ../../
    fi
elif [ ! -d $redcapSourcePath ]; then
    echo "The version of REDCap used for testing has changed.  The new version must be downloaded."
    ./download_redcap.sh $redcapVersion
fi

cd redcap_docker
docker compose up -d
cd ..

saveCoveragePath=redcap_source/save-code-coverage.php
if [ ! -e $saveCoveragePath ]; then
    # PHP will crash if this file doesn't exist due to the auto_prepend_file INI directive
    touch $saveCoveragePath
fi

htmlDirLineCount=`cat redcap_docker/docker-compose.yml | grep 'redcap_source/:/var/www/html' | awk '{$1=$1;print}' | grep -v '^#' | wc -l`
if [ $htmlDirLineCount = 0 ]; then
    # Reaching this point means the redcap_source dir is not being mounted in the container via the volumes section
    # of docker-compose.yml, and should be copied into the container instead.
    # We used to mount the redcap_source dir as a docker volume,
    # but this made many features take roughly 3 times as long on Windows,
    # due to cross filesystem performance limitations and Microsoft Defender on the fly scans.

    cd redcap_source

    if [[ $cypressBranch != 'dev' ]] && docker exec redcap_docker-app-1 test -d redcap_v$redcapVersion; then
        # No need to copy if the current redcap version is already there
        echo
    else
        # This could be an initial run or a newly added redcap version.
        echo Copying new REDCap version directories into the docker container...
        echo If this step hangs, consider adding a virus scanner exception for your redcap_cypress_docker directory.
        
        # This command copies the current redcap_v* dir and every other file under redcap_source except other redcap_v* dirs.
        ls -1| grep -v redcap_v | cat - <(echo redcap_v$redcapVersion) | grep -v external_modules | grep -v modules | xargs -I {} docker cp "{}" redcap_docker-app-1:/var/www/html

        # We used to use chown here, but that broke when we switched to a different docker base image.
        # Changing the permissions to 777 should work regardless of any future base image changes
        docker exec redcap_docker-app-1 chmod -R 777 temp edocs
    fi
    
    cd ..
fi

cd redcap_cypress

# Ensure the correct version of REDCap is used even if we're switching back and forth between redcap_cypress branches.
awk '{ gsub(/"redcap_version": ".*",/, "\"redcap_version\": \"'$redcapVersion'\","); print }' cypress.env.json > awk-temp && mv awk-temp cypress.env.json

# Ensure cypress.config.js has been updated to support the new EM test folder naming standard
awk '{ gsub(/\/automated-tests\//, "/automated[-_]tests/"); print }' cypress.config.js > awk-temp && mv awk-temp cypress.config.js

# We add "--no-save" to prevent minor modifications to package-lock.json (like libc lines).
# We add the other "--no" arguments to simplify output for less technical users.
# We don't really care about vulnerabilities since we're not hosting this project
npmInstallCommand="npm install --no-save --no-fund --no-audit"

rctfPath="../../rctf/"
if [ -d "$rctfPath" ]; then
    # Appending the path to the local copy of rctf is equivalent to running "npm link $rctfPath" after "npm install"
    npmInstallCommand="$npmInstallCommand $rctfPath"
fi

$npmInstallCommand

npm explore rctf -- npm run generate:hints

# Ideally we'd call "npm run redcap_rsvc:move_files" here instead of the following lines,
# but we can't do that currently because "redcap_rsvc:move_files" contains
# a "move-cli node_modules/redcap_rsvc redcap_rsvc" command which only makes sense in
# a cloud environment in its current form (would cause problems for local development).
rm -rf cypress/fixtures/cdisc_files cypress/fixtures/dictionaries cypress/fixtures/import_files
cp -a redcap_rsvc/Files/* cypress/fixtures/

continueFeaturePath="cypress/features/Continue Last Run.feature"
if [ ! -f "$continueFeaturePath" ]; then
    echo "Feature: Continue Last Run
    Scenario: Continue Last Run
        Given I replace this step with whatever step(s) I want to test on the fly" > "$continueFeaturePath"
fi

if [[ "$OSTYPE" == "msys" ]]; then
    # Work around this issue in Git Bash: https://github.com/cypress-io/cypress/issues/789
    SHELL=''
fi

npx cypress open --e2e --browser chrome