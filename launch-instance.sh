#!/bin/bash

# Exit on any error
set -e

# Function to log info
log_info() {
    echo "::info::$1"
}

# Function to log error and exit
log_error() {
    echo "::error::$1"
    exit 1
}

# Function to set GitHub Actions output
set_output() {
    log_info "Appending to GITHUB_OUTPUT: $1=$2"
    echo "$1=$2" >> "$GITHUB_OUTPUT"
}

get_random_slug() {
      # Generate random bytes, encode as base64, remove non-alphanumeric chars, and take 8 characters
      echo $(head -c 16 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)
}

# Check required inputs
[[ -z "$INPUT_AMI_ID" ]] && log_error "ami-id is required"
[[ -z "$INPUT_SUBNET_ID" ]] && log_error "subnet-id is required"
[[ -z "$INPUT_SECURITY_GROUP_ID" ]] && log_error "security-group-id is required"
[[ -z "$INPUT_TAG_NAME" ]] && log_error "tag-name is required"
[[ -z "$INPUT_TAG_VALUE" ]] && log_error "tag-value is required"
if [ -z "$INPUT_GITHUB_RUNNER_REGISTRATION_TOKEN" ]; then
    if [ -z "$INPUT_RUNNER_NAME" ] || [ -z "$INPUT_RUNNER_LABEL" ]; then
        echo "Error: When github-runner-registration-token is not provided, both runner-name and runner-label must be specified"
        exit 1
    fi
fi

# Get all block device mappings from the AMI
AMI_BLOCK_DEVICES=$(aws ec2 describe-images --image-ids "$INPUT_AMI_ID" --query 'Images[0].BlockDeviceMappings' --output json)

# Find the root device
ROOT_DEVICE_NAME=$(aws ec2 describe-images --image-ids "$INPUT_AMI_ID" --query 'Images[0].RootDeviceName' --output text)

# Get the size of the root device
ROOT_VOLUME_SIZE=$(echo "$AMI_BLOCK_DEVICES" | jq -r ".[] | select(.DeviceName == \"$ROOT_DEVICE_NAME\") | .Ebs.VolumeSize")

log_info "AMI root device: ${ROOT_DEVICE_NAME}, size: ${ROOT_VOLUME_SIZE}GB"

# Use input volume size or default to AMI size
VOLUME_SIZE=${INPUT_VOLUME_SIZE:-$((ROOT_VOLUME_SIZE))}

# Validate that we're not trying to make it smaller
if [ "$VOLUME_SIZE" -lt "$ROOT_VOLUME_SIZE" ]; then
    log_error "Cannot set volume size (${VOLUME_SIZE}GB) smaller than AMI volume size (${ROOT_VOLUME_SIZE}GB), using AMI volume size"
    VOLUME_SIZE="$ROOT_VOLUME_SIZE"
fi

log_info "Original AMI volume size: ${ROOT_VOLUME_SIZE}GB, using VOLUME_SIZE=${VOLUME_SIZE}GB"
log_info "Original AMI device name: ${ROOT_DEVICE_NAME}"

export RUNNER_NAME=${INPUT_RUNNER_NAME:-"github-runner-$(get_random_slug)"}
log_info "Using RUNNER_NAME=${RUNNER_NAME}"
export RUNNER_LABEL=${INPUT_RUNNER_LABEL:-"$(get_random_slug)"}
log_info "Using RUNNER_LABEL=${RUNNER_LABEL}"

DEFAULT_REGISTER_STARTUP_COMMANDS="#!/bin/bash

cd /home/ubuntu/actions-runner/
export RUNNER_ALLOW_RUNASROOT=1

./config.sh \\
  --url \"${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}\" \\
  --token \"${INPUT_GITHUB_RUNNER_REGISTRATION_TOKEN}\" \\
  --labels \"${RUNNER_LABEL}\" \\
  --name \"${RUNNER_NAME}\" \\
  --ephemeral

./run.sh"

DEFAULT_RUN_STARTUP_COMMANDS="#!/bin/bash

cd /home/ubuntu/actions-runner/
export RUNNER_ALLOW_RUNASROOT=1

./run.sh"

if [ -n "$INPUT_STARTUP_COMMANDS" ]; then
    STARTUP_COMMANDS=$(echo "$INPUT_STARTUP_COMMANDS" | envsubst)
elif [ -n "$INPUT_GITHUB_RUNNER_REGISTRATION_TOKEN" ]; then
    STARTUP_COMMANDS="$DEFAULT_REGISTER_STARTUP_COMMANDS"
else
    STARTUP_COMMANDS="$DEFAULT_RUN_STARTUP_COMMANDS"
fi


# Launch the instance
log_info "Launching EC2 instance from AMI ${INPUT_AMI_ID}"
INSTANCE_INFO=$(aws ec2 run-instances \
    --image-id "$INPUT_AMI_ID" \
    --instance-type "$INPUT_INSTANCE_TYPE" \
    --subnet-id "$INPUT_SUBNET_ID" \
    --security-group-ids "$INPUT_SECURITY_GROUP_ID" \
    ${INPUT_KEY_NAME:+--key-name "$INPUT_KEY_NAME"} \
    --associate-public-ip-address \
    --block-device-mappings \
        "DeviceName=${ROOT_DEVICE_NAME},Ebs={VolumeSize=${VOLUME_SIZE},VolumeType=gp3,DeleteOnTermination=true}" \
    --tag-specifications \
            "ResourceType=instance,Tags=[{Key=Name,Value=${RUNNER_NAME}},{Key=${INPUT_TAG_NAME},Value=${INPUT_TAG_VALUE}}]" \
            "ResourceType=network-interface,Tags=[{Key=${INPUT_TAG_NAME},Value=${INPUT_TAG_VALUE}}]" \
            "ResourceType=volume,Tags=[{Key=${INPUT_TAG_NAME},Value=${INPUT_TAG_VALUE}}]" \
    ${STARTUP_COMMANDS:+--user-data "$STARTUP_COMMANDS"} \
    ${INPUT_IAM_INSTANCE_PROFILE:+--iam-instance-profile "Name=$INPUT_IAM_INSTANCE_PROFILE"} \
    --output json)

# Get the instance ID
INSTANCE_ID=$(echo "$INSTANCE_INFO" | jq -r '.Instances[0].InstanceId')
log_info "Created instance: ${INSTANCE_ID}"

# Wait for instance to be ready if specified
if [[ "$INPUT_WAIT_FOR_READY" != "false" ]]; then
    log_info "Waiting for instance to be running..."
    aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"

    log_info "Waiting for status checks..."
    aws ec2 wait instance-status-ok --instance-ids "$INSTANCE_ID"
fi

log_info "Instance is ready"

# Get latest instance information
INSTANCE_INFO=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --output json)
INSTANCE_STATE=$(echo "$INSTANCE_INFO" | jq -r '.Reservations[0].Instances[0].State.Name')

set_output "runner-label" "$RUNNER_LABEL"
set_output "instance-id" "$INSTANCE_ID"
set_output "instance-state" "$INSTANCE_STATE"
