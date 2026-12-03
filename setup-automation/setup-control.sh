#!/bin/bash

# Ansible for RHEL Workshop - Control Node Setup Script
# This script configures the control node for the workshop

# Disable systemd-tmpfiles-setup to avoid conflicts
systemctl stop systemd-tmpfiles-setup.service 2>/dev/null || true
systemctl disable systemd-tmpfiles-setup.service 2>/dev/null || true

# Ensure rhel user has password and sudo
echo "Configuring rhel user..."
echo "rhel:ansible123!" | chpasswd
echo "rhel ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/rhel

# Install Ansible collections available from Galaxy
echo "Installing Ansible collections..."
ansible-galaxy collection install ansible.posix --force
ansible-galaxy collection install community.general --force
# ansible.controller is bundled with the AAP image, not available on Galaxy

# Create lab directories for rhel user
echo "Creating lab directories..."
mkdir -p /home/rhel/lab_inventory
mkdir -p /home/rhel/rhel-workshop
chown -R rhel:rhel /home/rhel/lab_inventory
chown -R rhel:rhel /home/rhel/rhel-workshop

# Create inventory file for command-line exercises
echo "Creating inventory file..."
cat > /home/rhel/lab_inventory/hosts << 'EOF'
[web]
node01
node02

[db]
node03

[all:vars]
ansible_user=rhel
ansible_password=ansible123!
ansible_ssh_common_args='-o StrictHostKeyChecking=no'
EOF

chown rhel:rhel /home/rhel/lab_inventory/hosts
chmod 644 /home/rhel/lab_inventory/hosts

# Create ansible.cfg for easier command-line usage
cat > /home/rhel/lab_inventory/ansible.cfg << 'EOF'
[defaults]
inventory = hosts
remote_user = rhel
host_key_checking = False
deprecation_warnings = False

[privilege_escalation]
become = True
become_method = sudo
become_user = root
become_ask_pass = False
EOF

chown rhel:rhel /home/rhel/lab_inventory/ansible.cfg
chmod 644 /home/rhel/lab_inventory/ansible.cfg

# Configure Automation Controller using ansible.controller collection
echo "Configuring AAP controller..."
cat > /tmp/aap-setup.yml << 'EOFAAP'
---
- name: Configure Ansible Automation Platform for RHEL Workshop
  hosts: localhost
  connection: local
  collections:
    - ansible.controller
  vars:
    controller_host: "https://localhost"
    controller_username: admin
    controller_password: ansible123!
    validate_certs: false
    controller_api: "{{ controller_host }}/api/controller/v2"
    workshop_organization: Workshop
    workshop_inventory: Workshop Inventory
    workshop_credential: Workshop Credential
    workshop_user: rhel
    workshop_groups:
      web: [node01, node02]
      db: [node03]
  module_defaults:
    ansible.builtin.uri:
      url_username: "{{ controller_username }}"
      url_password: "{{ controller_password }}"
      force_basic_auth: true
      validate_certs: "{{ validate_certs }}"
      follow_redirects: none
      timeout: 5
  tasks:

    - name: Wait for the authenticated AAP controller API
      ansible.builtin.uri:
        url: "{{ controller_api }}/config/"
      register: aap_config
      until: aap_config.status == 200 and aap_config.json.version is defined
      retries: 30
      delay: 4

    - name: Create Workshop Organization
      ansible.controller.organization:
        name: "{{ workshop_organization }}"
        description: "Ansible for RHEL Workshop Organization"
        state: present
        controller_host: "{{ controller_host }}"
        controller_username: "{{ controller_username }}"
        controller_password: "{{ controller_password }}"
        validate_certs: "{{ validate_certs }}"

    - name: Add Machine Credential for managed nodes
      no_log: true
      ansible.controller.credential:
        name: "{{ workshop_credential }}"
        organization: "{{ workshop_organization }}"
        credential_type: Machine
        controller_host: "{{ controller_host }}"
        controller_username: "{{ controller_username }}"
        controller_password: "{{ controller_password }}"
        validate_certs: "{{ validate_certs }}"
        inputs:
          username: "{{ workshop_user }}"
          password: ansible123!

    - name: Create Workshop Inventory
      ansible.controller.inventory:
        name: "{{ workshop_inventory }}"
        description: "RHEL nodes for workshop"
        organization: "{{ workshop_organization }}"
        kind: ''
        controller_host: "{{ controller_host }}"
        controller_username: "{{ controller_username }}"
        controller_password: "{{ controller_password }}"
        validate_certs: "{{ validate_certs }}"
        state: present

    - name: Add workshop hosts to the inventory
      ansible.controller.host:
        name: "{{ item }}"
        inventory: "{{ workshop_inventory }}"
        controller_host: "{{ controller_host }}"
        controller_username: "{{ controller_username }}"
        controller_password: "{{ controller_password }}"
        validate_certs: "{{ validate_certs }}"
        state: present
      loop: "{{ workshop_groups.values() | list | flatten | unique }}"

    - name: Add workshop groups and their hosts to the inventory
      ansible.controller.group:
        name: "{{ item.key }}"
        inventory: "{{ workshop_inventory }}"
        hosts: "{{ item.value }}"
        controller_host: "{{ controller_host }}"
        controller_username: "{{ controller_username }}"
        controller_password: "{{ controller_password }}"
        validate_certs: "{{ validate_certs }}"
        state: present
      loop: "{{ workshop_groups | dict2items }}"
      loop_control:
        label: "{{ item.key }}"

    - name: Verify the Workshop organization exists in AAP
      ansible.builtin.uri:
        url: "{{ controller_api }}/organizations/?name={{ workshop_organization | urlencode }}"
      register: workshop_org
      failed_when: workshop_org.status != 200 or workshop_org.json.count != 1

    - name: Verify Workshop Inventory exists in the Workshop organization
      ansible.builtin.uri:
        url: "{{ controller_api }}/inventories/?organization={{ workshop_org.json.results[0].id }}&name={{ workshop_inventory | urlencode }}"
      register: workshop_inventory_check
      failed_when: >-
        workshop_inventory_check.status != 200 or workshop_inventory_check.json.count != 1
        or workshop_inventory_check.json.results[0].kind != ''

    - name: Verify Workshop Credential is a configured Machine credential in Workshop
      no_log: true
      ansible.builtin.uri:
        url: "{{ controller_api }}/credentials/?organization={{ workshop_org.json.results[0].id }}&name={{ workshop_credential | urlencode }}"
      register: workshop_credential_check
      failed_when: >-
        workshop_credential_check.status != 200 or workshop_credential_check.json.count != 1
        or workshop_credential_check.json.results[0].kind != 'ssh'
        or workshop_credential_check.json.results[0].inputs.username | default('') != workshop_user
        or not (workshop_credential_check.json.results[0].inputs.password | default(''))

    - name: Read hosts and groups from the workshop inventory
      no_log: true
      ansible.builtin.uri:
        url: "{{ controller_api }}/inventories/{{ workshop_inventory_check.json.results[0].id }}/script/?hostvars=0"
      register: workshop_inventory_script

    - name: Verify each workshop group includes its expected hosts
      ansible.builtin.assert:
        that:
          - item.value | difference(workshop_inventory_script.json.get(item.key, {}).get('hosts', [])) | length == 0
        fail_msg: "Workshop Inventory group {{ item.key }} must contain {{ item.value | join(', ') }}."
      loop: "{{ workshop_groups | dict2items }}"
      loop_control:
        label: "{{ item.key }}"

EOFAAP

ANSIBLE_COLLECTIONS_PATH="/root/ansible-automation-platform-containerized-setup/collections/:/root/.ansible/collections/" \
  ANSIBLE_NOCOLOR=1 ansible-playbook /tmp/aap-setup.yml || exit "$?"

echo "Control node setup completed successfully!"
